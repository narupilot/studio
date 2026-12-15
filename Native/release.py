"""Official version, tag, build number and signed Sparkle feed."""
from pathlib import Path
from xml.sax.saxutils import escape
from xml.etree import ElementTree as ET
import os, re, sys, subprocess, plistlib

version = Path("VERSION").read_text().strip()
pattern = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
def parse(v):
    if not re.fullmatch(pattern, v):
        raise ValueError("Expected MAJOR.MINOR.PATCH")
    a,b,c = map(int,v.split("."))
    if a > 9998 or b > 99 or c > 99:
        raise ValueError("Version exceeds CFBundleVersion component limits")
    return a,b,c

a,b,c=parse(version)
build=f"{a+1}.{b}.{c}"
tag="v"+version
archive=f"naru-studio-{version}-arm64.zip"
url=f"https://github.com/narupilot/studio/releases/download/{tag}/{archive}"
identifier="studio.narupilot.app"
def run(*args):
    return subprocess.check_output(args,text=True).strip()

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
    run("swift","verify.swift",package,sig)
    ET.parse(feed)
    # These must fail even if the archive is otherwise well formed.
    import tempfile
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
    elif action=="gate":
        tags=run("git","tag","--list","v*").splitlines()
        versions=[parse(t[1:]) for t in tags if re.fullmatch(pattern,t[1:])]
        if tag in tags: print("false")
        elif versions and parse(version)<=max(versions): sys.exit("Refusing downgrade")
        elif any(t in tags for t in run("git","tag","--points-at","HEAD").splitlines()):
            sys.exit("Commit already released")
        else: print("true")
    else: sys.exit("unknown action")
