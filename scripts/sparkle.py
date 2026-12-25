#!/usr/bin/env python3
"""Stage direct apps separately from tap artifacts. Sign the archive and feed with an explicit key."""
import argparse
import base64
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from xml.etree import ElementTree as ET

FLAGS = {
    "SURequireSignedFeed": True,
    "SURequireFeedBundleIdentifier": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SUSignedFeedFailureExpirationInterval": 0,
    "SUAllowsPackageUpdates": False,
    "SUEnableAutomaticChecks": False,
    "SUAutomaticallyUpdate": False,
    "SUShowReleaseNotes": False,
}
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def build_driver(app, sdk):
    # Blood links native objects directly. Package the Objective-C driver with
    # Sparkle so its runtime class registration stays out of read-only apps.
    plugin = app / "Contents/PlugIns/Transfusion.bundle"
    contents = plugin / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "dev.cyriltovena.transfusion.driver",
        "CFBundleExecutable": "Transfusion",
        "CFBundlePackageType": "BNDL",
        "CFBundleVersion": "1",
        "NSPrincipalClass": "TFDriver",
    }))
    source = Path(__file__).resolve().parents[1] / "native/driver.m"
    run("xcrun", "clang", "-bundle", "-O2", "-fobjc-arc", "-Wall", "-Werror",
        "-arch", "arm64", "-arch", "x86_64", "-mmacosx-version-min=15.0",
        "-F", sdk, "-framework", "Sparkle", "-framework", "Foundation",
        "-Wl,-rpath,@loader_path/../../../../Frameworks",
        source, "-o", contents / "MacOS/Transfusion")
    run("codesign", "--force", "--sign", "-", plugin)


def stage(args):
    app = args.output / args.app.name
    if len(base64.b64decode(args.public_key, validate=True)) != 32:
        raise ValueError("Invalid Ed25519 public key")
    args.output.mkdir()
    run("ditto", args.app, app)
    framework = args.sdk / "Sparkle.framework"
    shutil.copytree(framework, app / "Contents/Frameworks/Sparkle.framework", symlinks=True)
    build_driver(app, args.sdk)
    (app / "Contents/Resources").mkdir(exist_ok=True)
    shutil.copyfile(args.sdk / "LICENSE", app / "Contents/Resources/Sparkle-LICENSE.txt")
    path = app / "Contents/Info.plist"
    info = plistlib.loads(path.read_bytes())
    info.update(FLAGS, SUPublicEDKey=args.public_key, SUFeedURL=args.feed)
    path.write_bytes(plistlib.dumps(info))


def release(args):
    info = plistlib.loads((args.app / "Contents/Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    build = info["CFBundleVersion"]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", build):
        raise ValueError("Expected stable version and numeric build")
    if info["SUFeedURL"] != args.feed or any(info.get(k) != v for k, v in FLAGS.items()):
        raise ValueError("Invalid Sparkle policy")
    framework = args.app / "Contents/Frameworks/Sparkle.framework"
    sdk = plistlib.loads((framework / "Resources/Info.plist").read_bytes())
    if sdk["CFBundleShortVersionString"] != "2.11.1":
        raise ValueError("Expected Sparkle 2.11.1")
    run("codesign", "--verify", "--deep", "--strict", "--all-architectures", args.app)
    driver = args.app / "Contents/PlugIns/Transfusion.bundle/Contents/MacOS/Transfusion"
    for exe in (args.app / "Contents/MacOS" / info["CFBundleExecutable"], framework / "Sparkle", driver):
        for arch in ("arm64", "x86_64"):
            run("lipo", exe, "-verify_arch", arch)
    key = args.key.read_bytes().strip()
    if not key:
        raise ValueError("An explicit key is required")

    def sign(*params):
        return run(args.sdk / "bin/sign_update", "--ed-key-file", "-", *params,
                   input=key + b"\n", stdout=subprocess.PIPE).stdout.decode().strip()

    with tempfile.TemporaryDirectory(dir=args.output.parent) as tmp:
        name = f"{args.repo.split('/')[1]}-{version}-direct-universal.zip"
        archive = Path(tmp) / name
        run("ditto", "-c", "-k", "--keepParent", args.app, archive)
        signature = sign("-p", archive)
        sign("--verify", archive, signature)
        # Bind the release to the key in the signed app, including on first publish.
        run("swift", Path(__file__).with_name("verify.swift"), archive, signature, info["SUPublicEDKey"])
        rss = ET.Element("rss", version="2.0")
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = args.app.stem
        ET.SubElement(channel, f"{{{NS}}}bundleIdentifier").text = info["CFBundleIdentifier"]
        item = ET.SubElement(channel, "item")
        ET.SubElement(item, "title").text = version
        for field, value in [("version", build), ("shortVersionString", version),
                             ("minimumSystemVersion", info.get("LSMinimumSystemVersion", "15.0"))]:
            ET.SubElement(item, f"{{{NS}}}{field}").text = value
        ET.SubElement(item, "enclosure", {
            "url": f"https://github.com/{args.repo}/releases/download/v{version}/{name}",
            "length": str(archive.stat().st_size), "type": "application/octet-stream",
            f"{{{NS}}}edSignature": signature,
        })
        feed = Path(tmp) / "appcast.xml"
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        sign(feed)
        sign("--verify", feed)
        args.output.mkdir()
        archive.rename(args.output / name)
        feed.rename(args.output / feed.name)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["stage", "release"])
    parser.add_argument("sdk", type=Path)
    parser.add_argument("repo")
    parser.add_argument("app", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--public-key")
    parser.add_argument("--key", type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9_-]+", args.repo):
        parser.error("Expected owner/repo")
    if args.app.suffix != ".app" or args.app.is_symlink() or args.output.exists():
        parser.error("Expected a real .app and a new output directory")
    args.feed = f"https://github.com/{args.repo}/releases/latest/download/appcast.xml"
    if args.command == "stage" and args.public_key:
        stage(args)
    elif args.command == "release" and args.key:
        release(args)
    else:
        parser.error("stage needs --public-key and release needs --key")


if __name__ == "__main__":
    main()
