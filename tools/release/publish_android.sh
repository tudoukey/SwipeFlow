#!/usr/bin/env bash
set -euo pipefail

REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
SHA="${GITHUB_SHA:?GITHUB_SHA is required}"
RUN_NUMBER="${GITHUB_RUN_NUMBER:-0}"
PUBSPEC="apps/swipe_flow/pubspec.yaml"
OUT_DIR="apps/swipe_flow/build/app/outputs/flutter-apk"
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

version="$(sed -n 's/^version: \([0-9.]*\)+\([0-9]*\)$/\1/p' "$PUBSPEC")"
build="$(sed -n 's/^version: \([0-9.]*\)+\([0-9]*\)$/\2/p' "$PUBSPEC")"
if [[ -z "$version" || -z "$build" ]]; then
  echo "Failed to parse version/build from $PUBSPEC" >&2
  exit 1
fi

TAG="v${version}+${build}"
TITLE="刷流 v${version}（构建 ${build} · 测试版）"
RELEASE_URL="https://github.com/${REPO}/releases/tag/${TAG}"

ABIS=(arm64-v8a armeabi-v7a x86_64)
ASSET_PATHS=()
for abi in "${ABIS[@]}"; do
  src="${OUT_DIR}/app-${abi}-release.apk"
  if [[ ! -f "$src" ]]; then
    echo "Missing built APK: $src" >&2
    exit 1
  fi
  dst="${STAGE_DIR}/SwipeFlow-${version}-${build}-android-${abi}-release.apk"
  cp "$src" "$dst"
  ASSET_PATHS+=("$dst")
done

COMMIT_MSG="$(git log -1 --pretty=%B | sed '/^$/q')"
NOTES_FILE="${STAGE_DIR}/release-notes.md"
if [[ -n "${RELEASE_NOTES:-}" ]]; then
  printf '%s\n' "$RELEASE_NOTES" > "$NOTES_FILE"
else
  cat > "$NOTES_FILE" <<NOTES
# 刷流 SwipeFlow ${version}（构建 ${build} · 测试版）

- 对应 Android #${RUN_NUMBER} 构建，提交 ${SHA:0:7}。
- ${COMMIT_MSG}
- 提供 arm64-v8a、armeabi-v7a、x86_64 三个 Android 包。
- 固定测试签名，仅供测试，可直接覆盖升级。
NOTES
fi

echo "==> Publishing GitHub Release ${TAG} (prerelease)..."
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release edit "$TAG" -R "$REPO" \
    --title "$TITLE" \
    --notes-file "$NOTES_FILE" \
    --prerelease
  gh release upload "$TAG" "${ASSET_PATHS[@]}" -R "$REPO" --clobber
else
  gh release create "$TAG" "${ASSET_PATHS[@]}" -R "$REPO" \
    --target "$SHA" \
    --title "$TITLE" \
    --notes-file "$NOTES_FILE" \
    --prerelease
fi

echo "==> Verifying uploaded APK assets..."
python3 - "$REPO" "$TAG" "${ASSET_PATHS[@]}" <<'PY'
import json, os, subprocess, sys

repo, tag, *paths = sys.argv[1:]
expected = {os.path.basename(p): os.path.getsize(p) for p in paths}
raw = subprocess.check_output(
    ["gh", "api", f"repos/{repo}/releases/tags/{tag}"], text=True
)
release = json.loads(raw)
actual = {a["name"]: a["size"] for a in release.get("assets", [])}
for name, size in expected.items():
    if actual.get(name) != size:
        raise SystemExit(
            f"Asset mismatch for {name}: expected {size}, got {actual.get(name)}"
        )
print("Verified all assets:", expected)
PY

echo "==> Deleting older app releases (keeping ${TAG} and all native-* releases)..."
python3 - "$REPO" "$TAG" <<'PY'
import json, re, subprocess, sys

repo, keep_tag = sys.argv[1:]
raw = subprocess.check_output(
    ["gh", "release", "list", "-R", repo, "--limit", "100", "--json", "tagName"],
    text=True,
)
for item in json.loads(raw):
    tag = item["tagName"]
    if tag == keep_tag:
        continue
    if tag.startswith("native-"):
        print("Keeping native dependency release:", tag)
        continue
    if re.match(r"^v\d+\.\d+\.\d+", tag):
        print("Deleting old app release:", tag)
        subprocess.check_call(
            ["gh", "release", "delete", tag, "-R", repo, "--yes"]
        )
    else:
        print("Skipping unrecognized release tag:", tag)
PY

echo "==> Updating assets/version.json and assets/releases.json..."
python3 - "$REPO" "$version" "$build" "$TAG" "$RELEASE_URL" "$NOTES_FILE" "${ASSET_PATHS[@]}" <<'PY'
import datetime, hashlib, json, os, sys

repo, version, build_str, tag, release_url, notes_file, *paths = sys.argv[1:]
build = int(build_str)
parts = [int(p) for p in version.split(".")]
while len(parts) < 3:
    parts.append(0)
version_num = parts[0] * 100000000 + parts[1] * 1000000 + parts[2] * 100000 + build

with open(notes_file, "r", encoding="utf-8") as f:
    changelog = f.read().strip() + "\n"

desc_lines = [
    ln for ln in changelog.splitlines()
    if ln.strip().startswith("-") or ln.strip().startswith("*")
]
version_desc = "\n".join(desc_lines) if desc_lines else changelog.strip()

files = []
for p in paths:
    name = os.path.basename(p)
    size_bytes = os.path.getsize(p)
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    files.append({
        "name": name,
        "size": f"{size_bytes / (1024 * 1024):.2f}mb",
        "downloads": 0,
        "url": f"https://github.com/{repo}/releases/download/{tag}/{name}",
        "size_bytes": size_bytes,
        "sha256": h.hexdigest(),
    })

version_data = {
    "version": version,
    "build_number": build,
    "version_num": version_num,
    "version_desc": version_desc,
    "prerelease": True,
    "download_url": release_url,
    "android_abis": ["arm64-v8a", "armeabi-v7a", "x86_64"],
    "platforms": {
        "android": {
            "version": version,
            "build_number": build,
            "version_num": version_num,
            "version_desc": version_desc,
            "prerelease": True,
            "download_url": release_url,
            "android_abis": ["arm64-v8a", "armeabi-v7a", "x86_64"],
        },
        "windows": {
            "version": version,
            "build_number": build,
            "version_num": version_num,
            "version_desc": version_desc,
            "prerelease": True,
            "download_url": release_url,
            "windows_msix_available": False,
        },
    },
    "windows_msix_available": False,
}

with open("assets/version.json", "w", encoding="utf-8") as f:
    json.dump(version_data, f, ensure_ascii=False, indent=2)
    f.write("\n")

with open("assets/releases.json", "r", encoding="utf-8") as f:
    releases = json.load(f)

owner = repo.split("/")[0]
new_entry = {
    "version": version,
    "build_number": build,
    "title": f"刷流 SwipeFlow v{version}（构建 {build} · 测试版）",
    "date": datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))).strftime("%Y-%m-%d"),
    "github": release_url,
    "author": {
        "name": owner,
        "avatar": f"https://github.com/{owner}.png",
    },
    "changelog": changelog,
    "files": files,
}

releases = [
    r for r in releases
    if not (str(r.get("version")) == version and int(r.get("build_number", -1)) == build)
]
releases.insert(0, new_entry)

with open("assets/releases.json", "w", encoding="utf-8") as f:
    json.dump(releases, f, ensure_ascii=False, indent=2)
    f.write("\n")

print(f"Updated version.json ({version}+{build}, version_num={version_num}) and releases.json")
PY

if [[ "${GITHUB_REF:-}" != "refs/heads/master" ]]; then
  echo "Skipping feed commit because GITHUB_REF=${GITHUB_REF:-unknown} is not refs/heads/master"
  exit 0
fi

echo "==> Committing updated feed files to master [skip ci]..."
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add assets/version.json assets/releases.json
if git diff --cached --quiet; then
  echo "Feed files already up to date."
else
  git commit -m "chore(release): publish ${TAG} feed metadata [skip ci]"
  git pull --rebase --autostash origin master
  git push origin HEAD:master
fi
