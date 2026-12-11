#!/usr/bin/env python3
import argparse
import base64
import json
import os
from pathlib import Path
import stat
import subprocess
import time


def encode(value):
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def decode(value):
    raw = base64.b64decode(value + "=" * (-len(value) % 4), altchars=b"-_", validate=True)
    if encode(raw) != value:
        raise ValueError("Invalid base64url")
    return raw


parser = argparse.ArgumentParser(description="Sign an ipFeat Android activation request")
parser.add_argument("request", help="The activation request copied from ipFeat")
parser.add_argument("--days", type=int, default=365, choices=range(1, 367), metavar="1–366")
parser.add_argument("--key", type=Path, default=Path.home() / ".config/ipfeat-android/activation-issuer.pem")
args = parser.parse_args()
try:
    device, nonce = args.request.strip().split(".")
    if len(decode(device)) != 32 or len(decode(nonce)) != 16:
        raise ValueError("Invalid request length")
    key_stat = args.key.lstat()
    if not stat.S_ISREG(key_stat.st_mode) or key_stat.st_uid != os.getuid() or key_stat.st_mode & 0o077:
        raise ValueError("Issuer key must be a regular file owned by you with permissions 0600 or stricter")
    public = subprocess.run(["openssl", "pkey", "-in", str(args.key), "-pubout", "-outform", "DER"],
                            check=True, stdout=subprocess.PIPE).stdout
    expected = (Path(__file__).resolve().parent.parent / "engine/android_activation_public.txt").read_text().strip()
    if base64.b64encode(public).decode("ascii") != expected:
        raise ValueError("Issuer key does not match the public key embedded in ipFeat")
    now = int(time.time())
    payload = json.dumps({"v": 1, "scope": "android-pro", "device": device, "nonce": nonce,
                          "iat": now, "exp": now + args.days * 86400}, separators=(",", ":")).encode()
    signature = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(args.key)],
                               input=payload, check=True, stdout=subprocess.PIPE).stdout
except (OSError, ValueError, subprocess.CalledProcessError) as exc:
    parser.error(str(exc))
print(f"{encode(payload)}.{encode(signature)}")
