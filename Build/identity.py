"""Bind NXForgeGG's cache identity to the exact host from the SHA-pinned IPA."""
import hashlib
import plistlib
import sys
import zipfile
from pathlib import Path

def stamp(archive, app):
    with zipfile.ZipFile(archive) as z:
        original = z.read("Payload/HyperCore.app/host-prebuilt.dylib")
        meta = plistlib.loads(z.read("Payload/HyperCore.app/HyperBuild.plist"))
    if (app/"host-prebuilt.dylib").read_bytes() != original:
        raise ValueError("Host bytes differ from the validated release")
    digest = hashlib.sha256(original).hexdigest()
    chain = meta["shader_chain"]
    if chain != meta["rust_shader_chain"] or chain.encode() not in original:
        raise ValueError("Incompatible host shader chain")
    print("Upstream build hash:", meta["host_sha256"], "Packaged host:", digest)
    meta["host_sha256"] = digest
    meta["framework_id"] = hashlib.sha256((digest + chain).encode()).hexdigest()[:16]
    meta["app_build"] = "NXForgeGG-" + meta["app_build"].rsplit("-", 1)[0] + "-" + digest[:8]
    (app/"HyperBuild.plist").write_bytes(plistlib.dumps(meta))

if __name__ == "__main__":
    stamp(Path(sys.argv[1]), Path(sys.argv[2]))
