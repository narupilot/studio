"""Official version, tag, build number and signed Sparkle feed."""
from pathlib import Path
from xml.sax.saxutils import escape
from xml.etree import ElementTree as ET
import os, re, sys, subprocess, plistlib, tempfile

version = Path("VERSION").read_text().strip()
pattern = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
def parse(v):
    if not re.fullmatch(pattern, v):
        raise ValueError("Expected MAJOR.MINOR.PATCH")
    a,b,c = map(int,v.split("."))
    if a > 9998 or b > 99 or c > 99:
        raise ValueError("Version exceeds CFBundleVersion component limits")
    return a,b,c

def build_number(value):
    major, minor, patch = parse(value)
    return f"{major + 1}.{minor}.{patch}"

def archive_name(value):
    return f"naru-studio-{value}-arm64.zip"

def archive_url(value):
    return f"https://github.com/narupilot/studio/releases/download/v{value}/{archive_name(value)}"

build=build_number(version)
tag="v"+version
archive=archive_name(version)
url=archive_url(version)
identifier="studio.narupilot.app"
def run(*args):
    return subprocess.check_output(args,text=True).strip()

def verify_dist(dist, expected):
    """Verify the pinned Sparkle 2.11 feed and archive with only the public key."""
    expected_build = build_number(expected)
    package = dist / archive_name(expected)
    feed = dist / "appcast.xml"
    if feed.stat().st_size > 1_048_576:
        raise ValueError("Unexpected appcast size")
    # The signed length covers the XML up to the embedded signature comment.
    # Reject extra input instead of parsing unsigned XML after the signed prefix.
    content, marker, suffix = feed.read_bytes().partition(b"<!-- sparkle-signatures:\n")
    match = re.fullmatch(rb"edSignature: ([a-zA-Z0-9+/]{86}==)\nlength: ([0-9]+)\n-->\n?", suffix)
    if not marker or not match or len(content) != int(match[2]):
        raise ValueError("Invalid signed appcast envelope")
    with tempfile.TemporaryDirectory() as tmp:
        payload = Path(tmp) / "signed.xml"
        payload.write_bytes(content)
        run("swift", "verify.swift", payload, match[1].decode("ascii"))
    root = ET.fromstring(content)
    ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
    fields = {
        f"{ns}version": expected_build,
        f"{ns}shortVersionString": expected,
        f"{ns}minimumSystemVersion": "26.0",
    }
    if len(root.findall("channel")) != 1 or root.findtext(f"channel/{ns}bundleIdentifier") != identifier:
        raise ValueError("Unexpected appcast identity")
    items = root.findall("channel/item")
    if len(items) != 1 or any(items[0].findtext(k) != v for k, v in fields.items()):
        raise ValueError("Unexpected update version or platform")
    entries = items[0].findall("enclosure")
    if len(entries) != 1 or entries[0].get("url") != archive_url(expected):
        raise ValueError("Unexpected update location")
    if entries[0].get("length") != str(package.stat().st_size):
        raise ValueError("Unexpected archive size")
    run("swift", "verify.swift", package, entries[0].attrib[ns + "edSignature"])
    print(f"Verified signed appcast and arm64 ZIP for v{expected}")

def should_publish(requested, tags, at_head):
    candidate = parse(requested)
    if "v" + requested in tags:
        return False
    previous = [parse(t[1:]) for t in tags if t.startswith("v") and re.fullmatch(pattern, t[1:])]
    if previous and candidate <= max(previous):
        raise ValueError("Refusing downgrade")
    if any(t in tags for t in at_head):
        raise ValueError("Commit already released")
    return True

def sign():
    dist=Path("dist")
    info=plistlib.loads((dist/"naru studio.app/Contents/Info.plist").read_bytes())
    for key,value in dict(CFBundleIdentifier=identifier,CFBundleVersion=build,CFBundleShortVersionString=version,
                          SUPublicEDKey=Path("sparkle.pub").read_text().strip()).items():
        if info[key]!=value: raise ValueError(key)
    key=os.environ.get("SIGN_KEY_FILE")
    signer=[".build/sparkle/bin/sign_update"]+(["--ed-key-file",key] if key else ["--account",identifier])
    notes=Path("Changes",version+".md").read_text().strip()
    package=dist/archive
    sig=run(*signer,"-p",package)
    feed=dist/"appcast.xml"
    feed.write_text(f'''<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel>
<title>naru studio</title>
<sparkle:bundleIdentifier>{identifier}</sparkle:bundleIdentifier>
<item>
<title>naru studio {version}</title>
<sparkle:version>{build}</sparkle:version>
<sparkle:shortVersionString>{version}</sparkle:shortVersionString>
<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
<description sparkle:format="plain-text">{escape(notes)}</description>
<enclosure url="{url}" length="{package.stat().st_size}" sparkle:edSignature="{sig}" type="application/octet-stream"/>
</item>
</channel>
</rss>
''')
    run(*signer,feed)
    run(*signer,"--verify",feed)
    run(*signer,"--verify",package,sig)
    verify_dist(dist, version)
    # These must fail even if the archive is otherwise well formed.
    with tempfile.TemporaryDirectory() as tmp:
        broken=Path(tmp)/"corrupt.zip"
        broken.write_bytes(package.read_bytes()[:-32])
        wrong=("B" if sig[0]=="A" else "A")+sig[1:]
        for path,signature in [(broken,sig),(package,wrong)]:
            if subprocess.run(["swift","verify.swift",path,signature]).returncode != 1:
                raise ValueError("Invalid signature was not rejected")
        tampered=Path(tmp)/"modified.xml"
        tampered.write_bytes(feed.read_bytes().replace(b"naru studio",b"wrong title"))
        if subprocess.run([*signer,"--verify",tampered],capture_output=True).returncode==0:
            raise ValueError("Invalid appcast was not rejected")

if __name__=="__main__":
    action=sys.argv[1]
    if action=="build": print(build)
    elif action=="sign": sign()
    elif action=="verify": verify_dist(Path(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else version)
    elif action=="gate":
        tags=run("git","tag","--list","v*").splitlines()
        at_head=run("git","tag","--points-at","HEAD").splitlines()
        print("true" if should_publish(version,tags,at_head) else "false")
    else: sys.exit("unknown action")
