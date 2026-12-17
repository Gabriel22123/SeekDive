"""Inspect Git objects locally. Report categories and counts only, even on errors."""

from collections import Counter
import ipaddress
import os
import re
import subprocess
import sys
import unicodedata
from urllib.parse import unquote


# A source-only tree. Unknown binaries, opaque pointers and oversized objects
# require review outside CI since their contents cannot be checked as text.
MAX_BYTES = 2 * 1024 * 1024
ARTIFACT = re.compile(
    r"(?:^|/)(?:\.build|\.check\.[^/]+|Build|DerivedData|Release|xcuserdata|"
    r"\.DS_Store|\.env(?:\.[^/]+)?|\.netrc|\.git-credentials|\.ssh|\.aws|"
    r"(?:id_rsa|id_ed25519)(?:\.pub)?|signing-identity|[^/]+\.(?:app|xpc|"
    r"bundle|framework|xcarchive|xcuserstate|dsym|pkg|dmg|ipa|zip|tar|gz|"
    r"tgz|7z|dylib|so|o|aiff?|log|pem|key|p12|pfx|cer|crt|der|csr|"
    r"keychain(?:-db)?|mobileprovision|provisionprofile))(?:/|$)", re.I)
EMAIL = re.compile(r"(?<![\w.+%-])[\w.+%-]+@[\w-]+(?:\.[\w-]+)+", re.I)
ADDRESS = re.compile(
    r"(?<![\w.])\d{1,3}(?:\.\d{1,3}){3}(?![\w.])|"
    r"(?<![\w:])(?:[a-f0-9]{0,4}:){2,7}[a-f0-9]{0,4}(?![\w:])", re.I)
PATTERNS = {
    "local-path": re.compile(
        r"(?<![\w.-])(?:[a-z]:)?[/\\]{1,4}(?:users|home|volumes|root|"
        r"(?:private/)?var/folders|documents and settings)[/\\]+[\w.-]", re.I),
    "private-host": re.compile(
        r"(?:\b(?:https?|ssh|git)://(?:localhost|[\w.-]+\.(?:local|lan|corp|internal|intranet))"
        r"|(?<![\w.-])(?:[\w-]+\.){2,}(?:lan|corp|internal|intranet))(?=[:/\s'\"?#]|$)", re.I),
    "key-material": re.compile(
        r"-----BEGIN (?:[A-Z0-9 -]+ )?(?:PRIVATE KEY(?: BLOCK)?|CERTIFICATE)-----"
        r"|(?:ssh-(?:rsa|ed25519)|ecdsa-sha2-[\w-]+)\s+[A-Za-z0-9+/]{30,}"
        r"|\b(?:[\w-]{0,64}sign(?:ing)?[_-]?id|fingerprint)\s*[:=]\s*['\"]?[a-f0-9]{40,}", re.I),
    "access-token": re.compile(
        r"(?<![\w-])(?:sk-[a-z0-9_-]{16,}|gh[pousr]_[a-z0-9_]{16,}|"
        r"github_pat_[a-z0-9_]{16,}|xox[baprs]-[a-z0-9-]{16,}|"
        r"glpat-[a-z0-9_-]{16,}|(?:AKIA|ASIA)[A-Z0-9]{16}\b|AIza[a-z0-9_-]{32,}|"
        r"eyJ[a-z0-9_-]{8,}\.[a-z0-9_-]{8,}\.[a-z0-9_-]{8,})", re.I),
    "credentials": re.compile(
        r"\b(?:basic|bearer)\s+[a-z0-9.+/_~=-]{16,}"
        r"|(?:\b(?:[\w-]{0,64}[_-])?(?:password|passwd|passphrase|api[_-]?key|"
        r"secret(?:[_-]?(?:access[_-]?)?key)?|token)|密码|令牌|密钥)"
        # Short, unquoted identifier-like values are common in source.
        r"""["']?\s*[:=：]\s*(?:["'][a-z0-9./+_~!@#$%^*=-]{10,}"""
        r"|(?=[a-z0-9./+_~!@#$%^*=-]{0,64}[\d!@#$%^*])[a-z0-9./+_~!@#$%^*=-]{12,}"
        r"|[a-z0-9_+/=~-]{20,})", re.I),
    "opaque-data": re.compile(
        r"(?m)^version https://git-lfs\.github\.com/spec/v1$|"
        r"[\x00-\x08\x0b\x0c\x0e-\x1f\u200b-\u200f\u202a-\u202e\u2066-\u2069]"),
}


def git(*args):
    # Raw objects avoid worktree hooks, filters and diff drivers. No lazy fetch.
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="",
               GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT="0")
    return subprocess.run(
        ["git", "--no-replace-objects", *args], check=True, env=env,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ).stdout


def anonymous(address):
    local, _, domain = address.lower().rpartition("@")
    return bool(local) and (domain.endswith(".invalid") or
                            domain == "users.noreply.github.com" or
                            (domain == "github.com" and local == "noreply"))


def private_ip(candidate):
    if candidate == "::":  # Also a common source code separator.
        return False
    try:
        address = ipaddress.ip_address(candidate)
        return address.is_private or address.is_loopback or address.is_link_local
    except ValueError:
        return False


def inspect(data, *, path=False, commit=False):
    try:
        text = unicodedata.normalize("NFKC", data.decode("utf-8"))
    except UnicodeDecodeError:
        return {"opaque-data"}
    hits = set()
    if commit:
        headers = text.partition("\n\n")[0].splitlines()
        for field in ("author ", "committer "):
            rows = [row for row in headers if row.startswith(field)]
            identity = re.fullmatch(r"[^<>]+<([^<>]+)> \d+ [+-]\d{4}", rows[0]) if len(rows) == 1 else None
            if not identity or not anonymous(identity[1]):
                hits.add("identity")
    for value in {text, unquote(text)}:
        if path and ARTIFACT.search(value.replace("\\", "/")):
            hits.add("artifact")
        if any(not anonymous(m[0]) for m in EMAIL.finditer(value)):
            hits.add("email")
        if any(private_ip(m[0]) for m in ADDRESS.finditer(value)):
            hits.add("private-address")
        target = "/" + value if path else value
        hits.update(category for category, pattern in PATTERNS.items() if pattern.search(target))
    return hits


def main():
    if git("rev-parse", "--is-shallow-repository").strip() != b"false":
        print("Privacy check requires full history.")
        return 2
    # Include detached HEAD (e.g. a PR merge) as well as all fetched branches.
    commits = git("rev-list", "--all", "HEAD").splitlines()
    if not commits:
        raise ValueError
    paths, blobs, issues = set(), set(), Counter()
    for commit in commits:
        issues.update(inspect(git("cat-file", "commit", commit), commit=True))
        # Check paths independently. A rename can expose data without changing a blob.
        for entry in git("ls-tree", "-r", "-z", "--full-tree", commit).split(b"\0"):
            if not entry:
                continue
            meta, path = entry.split(b"\t", 1)
            mode, kind, oid = meta.split()
            if path not in paths:
                paths.add(path)
                issues.update(inspect(path, path=True))
            if kind != b"blob" or mode not in {b"100644", b"100755"}:
                issues["unsupported-entry"] += 1
            elif oid not in blobs:
                blobs.add(oid)
                if int(git("cat-file", "-s", oid)) > MAX_BYTES:
                    issues["oversize"] += 1
                else:
                    issues.update(inspect(git("cat-file", "blob", oid)))
    if issues:
        print("Privacy check failed (" + ", ".join(f"{k}={v}" for k, v in sorted(issues.items())) + ").")
        return 1
    print(f"Privacy check passed ({len(commits)} commits, {len(paths)} paths, {len(blobs)} blobs).")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        print("Privacy check could not inspect all objects.")
        sys.exit(2)
