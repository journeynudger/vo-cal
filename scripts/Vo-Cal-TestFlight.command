#!/bin/bash
# Run from the Vo-Cal checkout on the signing Mac. No merges, backend deployments
# or database changes. Use --check for read-only Apple and API checks.
set -euo pipefail
umask 077
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
cd "$(dirname "$0")/.."
die() { printf '\n%s\n' "$*" >&2; exit 1; }
[[ $# -le 1 ]] || die "Expected at most one option."
case "${1:-}" in
    ""|--check) ;;
    *) die "Usage: $0 [--check]" ;;
esac
spec=apps/ios/project.yml
lane=.claude/skills/publish
python="$HOME/Code/vo-cal/services/api/.venv/bin/python"
[[ -x "$python" ]] || python=services/api/.venv/bin/python
[[ -x "$python" ]] || die "Install the API project dependencies with uv sync in services/api first."
"$python" -c 'import jwt, cryptography' || die "PyJWT and cryptography are required for the Apple build check."
version=$(awk '/^[[:space:]]*MARKETING_VERSION:/ {gsub(/"/,"",$2); print $2; exit}' "$spec")
build=$(awk '/^[[:space:]]*CURRENT_PROJECT_VERSION:/ {print $2; exit}' "$spec")
[[ "$build" =~ ^[1-9][0-9]*$ && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Invalid version in project.yml."
keyid=$(awk '/^  -authenticationKeyID / {print $2; exit}' "$lane/SKILL.md")
issuer=$(awk '/^  -authenticationKeyIssuerID / {print $2; exit}' "$lane/SKILL.md")
key="$HOME/.appstoreconnect/private_keys/AuthKey_${keyid}.p8"
[[ -n "$issuer" && -n "$keyid" && -r "$key" ]] || die "Missing Vo-Cal upload key on this Mac."
auth=(-allowProvisioningUpdates -authenticationKeyPath "$key" -authenticationKeyID "$keyid" -authenticationKeyIssuerID "$issuer")
echo "Vo-Cal $version ($build)"
git diff --quiet && git diff --cached --quiet || die "Commit the release changes before archiving."
[[ -z "$(git ls-files --others --exclude-standard -- apps/ios Sources services/api/src)" ]] || die "Review untracked source files before archiving."
for source in apps/ios/VoCal/Views/VoiceLog/TalkView.swift services/api/src/api/parser/picker.py; do
    [[ -s "$source" ]] || die "This checkout lacks the voice and food release. Use the complete release branch."
done
grep -q 'Log or ask' apps/ios/VoCal/VoCalApp.swift || die "Missing the simplified mic interface."
[[ "$build" -ge 35 ]] || die "This release needs the build number bump from the release branch."
team=$(/usr/libexec/PlistBuddy -c 'Print :teamID' "$lane/ExportOptions.plist")
[[ "$team" == TD7DDZ2T78 ]] || die "Wrong Apple developer team."
[[ "$(/usr/libexec/PlistBuddy -c 'Print :destination' "$lane/ExportOptions.plist")" == upload ]] || die "Unexpected export destination."
[[ "$(/usr/libexec/PlistBuddy -c 'Print :manageAppVersionAndBuildNumber' "$lane/ExportOptions.plist")" == false ]] || die "Xcode must preserve the chosen build number."

check_release() {
    "$python" - "$1" "$build" "$issuer" "$keyid" "$key" <<'PY'
import json, re, sys, time
from pathlib import Path
from urllib.request import build_opener, HTTPRedirectHandler, Request
from urllib.parse import urlencode, urlparse
from urllib.error import HTTPError, URLError
import jwt

mode, build, issuer, kid, key = sys.argv[1:]
apple = "https://api.appstoreconnect.apple.com"
prod = "https://vo-cal.fly.dev"

class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

def read(url):
    headers = {"Accept": "application/json"}
    if url.startswith(apple + "/v1/"):
        now = int(time.time())
        token = jwt.encode({"iss": issuer, "iat": now - 10, "exp": now + 300, "aud": "appstoreconnect-v1"},
                           Path(key).read_bytes(), algorithm="ES256", headers={"kid": kid, "typ":"JWT"})
        headers["Authorization"] = "Bearer " + token
    elif not url.startswith(prod + "/"):
        sys.exit("Unexpected server in a paginated response.")
    try:
        with build_opener(NoRedirect()).open(Request(url, headers=headers), timeout=30) as response:
            return json.load(response)
    except HTTPError as exc:
        sys.exit(f"{urlparse(url).hostname} returned HTTP {exc.code}. Check the account or service.")
    except (URLError, TimeoutError, ValueError) as exc:
        sys.exit(f"Could not check {urlparse(url).hostname} ({type(exc).__name__}).")

def builds(app):
    url = apple + "/v1/apps/" + app + "/builds?limit=100"
    while url:
        page = read(url)
        yield from (record["attributes"] for record in page["data"])
        url = page.get("links", {}).get("next")

bundle = "com.vo-cal.app"
apps = read(apple + "/v1/apps?" + urlencode({"filter[bundleId]": bundle}))["data"]
if len(apps) != 1 or apps[0]["attributes"]["bundleId"] != bundle:
    sys.exit("Could not identify a unique Vo-Cal app on this Apple team.")
app = apps[0]["id"]
print(f"https://appstoreconnect.apple.com/apps/{app}/testflight/ios", flush=True)
if mode == "status":
    for _ in range(40):
        row = next((item for item in builds(app) if item["version"] == build), None)
        state = row["processingState"] if row else "Awaiting the Apple receipt"
        print(f"Build {build} · {state}", flush=True)
        if state == "VALID":
            sys.exit(0)
        if state in {"FAILED", "INVALID"}:
            sys.exit("Apple rejected processing. Check the build details before another upload.")
        time.sleep(20)
    sys.exit("Upload returned successfully but processing is unconfirmed. Check TestFlight before retrying.")

versions = [row["version"] for row in builds(app)]
if any(not re.fullmatch(r"\d+(\.\d+){0,2}", value) for value in versions):
    sys.exit("Unexpected Apple build number. Check it manually before uploading.")
highest = max((int(v.split(".")[0]) for v in versions), default=0)
print(f"Highest Apple build number across all versions is {highest}.")
if int(build) <= highest:
    sys.exit(f"Build {build} is not new. Check TestFlight before bumping to {highest + 1}.")
if read(prod + "/health").get("status") != "ok":
    sys.exit("Production health check failed.")
schema = read(prod + "/openapi.json")
paths = schema["paths"]
required = {"/transcribe":"post", "/parse":"post", "/parse/foods":"post", "/assist/ask":"post",
            "/meals":"post", "/meals/today":"get", "/meals/water":"post", "/foods/personal":"post"}
missing = [route for route, verb in required.items() if verb not in paths.get(route, {})]
if not any(route.startswith("/foods/barcode/{") and "get" in entry for route, entry in paths.items()):
    missing.append("/foods/barcode/{code}")
if not any("personal_food_id" in model.get("properties", {}) for model in schema["components"]["schemas"].values()):
    missing.append("personal_food_id")
if missing:
    sys.exit("Deploy the matching Vo-Cal API first. Missing " + ", ".join(missing))
print("The production service advertises the required routes.")
PY
}

check_release check
[[ "${1:-}" != "--check" ]] || exit 0
command -v xcodegen >/dev/null || die "XcodeGen is missing."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/testflight-$build.XXXXXX")
echo "Archive and logs will be saved in $work"
lock="$PWD/.build/testflight-$build.lock"
mkdir "$lock" 2>/dev/null || die "An upload may already be in progress for this build. Check TestFlight."
trap 'rmdir "$lock" || true' EXIT
receipt="$PWD/.build/testflight-$build.submitted"
[[ ! -f "$receipt" ]] || die "Xcode previously submitted this build. Check TestFlight."
run_stage() {
    local name=$1
    shift
    echo "$name…"
    if ! "$@" >"$work/$name.log" 2>&1; then
        tail -30 "$work/$name.log" >&2
        die "Check $work/$name.log"
    fi
}
# The release number has already been set by bump-version.sh. Never bump on retry.
run_stage tests swift test
run_stage generate make ios-generate
project=apps/ios/VoCal.xcodeproj
pins="$project/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$pins"
cp apps/ios/ci_scripts/Package.resolved "$pins/Package.resolved"
archive="$work/VoCal.xcarchive"
run_stage archive xcodebuild archive -project "$project" -scheme VoCal -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$archive" \
    -onlyUsePackageVersionsFromResolvedFile DEVELOPMENT_TEAM="$team" "${auth[@]}"
app="$archive/Products/Applications/VoCal.app"
field() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Info.plist"; }
[[ "$(field CFBundleIdentifier)" == com.vo-cal.app && "$(field CFBundleVersion)" == "$build" \
   && "$(field CFBundleShortVersionString)" == "$version" ]] || die "Unexpected app or version in the archive."
[[ "$(field VOCAL_API_BASE_URL)" == https://vo-cal.fly.dev ]] || die "Archive is pointed at the wrong API."
[[ "$(field VOCAL_SUPABASE_URL)" == https://cwrgfibbwwfturvhazlk.supabase.co ]] || die "Unexpected auth server."
[[ -s "$app/dictionary_seed.json" ]] || die "The food catalog was not bundled."
for purpose in NSMicrophoneUsageDescription NSCameraUsageDescription; do
    [[ -n "$(field "$purpose")" ]] || die "Missing permission description $purpose."
done
codesign --verify --strict --deep "$app"
check_release check
run_stage upload xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/export" \
    -exportOptionsPlist "$lane/ExportOptions.plist" "${auth[@]}"
printf '%s\n' "$archive" >"$receipt"
echo "Xcode submitted build $build. Waiting for Apple to process it."
check_release status
echo "Apple confirmed a valid Vo-Cal build $build. No tester groups were changed by this script."
