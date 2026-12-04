#!/bin/zsh
# Marks what shipped: tags the commit a version on the App Store was built from, and makes
# its release on GitHub.
#   tools/release.sh 1.0.1                        the commit the uploaded 1.0.1 archive was built from
#   tools/release.sh 1.0.1 <commit>               a commit named by hand
#   tools/release.sh 1.0.1 <commit> "What's new"  with the text the App Store shows for it
#
# Run it when the version is live, not when it is uploaded: an upload can still be rejected.
# It stops unless the App Store shows that version (FORCE=1 tags it anyway), the commit is on
# main on GitHub, and the commit's own version number is the one named.
#
# The commit comes from the archive: tools/app-store-upload.sh writes it in a file beside it,
# and another once the archive is uploaded. The tag is v<version>, and never moves once made.
set -o pipefail
cd "$(dirname "$0")/.."
version=$1 commit=$2 notes=$3
[[ -n "$version" ]] || { echo "Which version? For example: tools/release.sh 1.0.1"; exit 1; }
tag="v$version"

git fetch -q origin --tags || { echo "GitHub could not be reached."; exit 1; }
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && { echo "$tag already exists: $(git rev-parse --short "$tag^{commit}"). A tag is not moved."; exit 1; }

if [[ -z "$commit" ]]; then
  # The newest archive of this version that was uploaded.
  for archive in $HOME/Library/Developer/Xcode/Archives/*/Resident\ *.xcarchive(NOm); do
    record=${archive%.xcarchive}
    [[ -f "$record.commit.txt" && -f "$record.uploaded.txt" ]] || continue
    built=$(/usr/libexec/PlistBuddy -c "Print :ApplicationProperties:CFBundleShortVersionString" "$archive/Info.plist" 2>/dev/null)
    [[ "$built" == "$version" ]] && { commit=$(cat "$record.commit.txt"); echo "From $(basename "$archive")"; break; }
  done
  [[ -n "$commit" ]] || { echo "No uploaded archive of $version says which commit it was built from. Name the commit: tools/release.sh $version <commit>"; exit 1; }
fi
commit=$(git rev-parse -q --verify "$commit^{commit}") || { echo "There is no such commit."; exit 1; }
short=$(git rev-parse --short "$commit")
git merge-base --is-ancestor "$commit" origin/main || { echo "$short is not on main on GitHub. Push it first."; exit 1; }
inside=$(git show "$commit:project.yml" | sed -n 's/.*MARKETING_VERSION: *"\{0,1\}\([0-9.]*\).*/\1/p' | head -1)
[[ "$inside" == "$version" ]] || { echo "$short builds version $inside, not $version."; exit 1; }

# What the App Store shows now, from Apple's public lookup. The app's number is in the link the site uses.
link=$(sed -n 's/^app_store: *//p' site/_config.yml)
number=${${link##*/id}%%[^0-9]*}
live=$(curl -s -m 20 "https://itunes.apple.com/lookup?id=$number" | python3 -I -c '
import json, sys
found = json.load(sys.stdin).get("results", [])
if found: print(found[0].get("version", ""), found[0].get("currentVersionReleaseDate", "")[:10])
' 2>/dev/null)
shown=${live%% *} day=${live##* }
if [[ "$shown" != "$version" ]]; then
  echo "The App Store shows version ${shown:-none}, not $version."
  [[ -n "$FORCE" ]] || { echo "Nothing was tagged. If $version did ship, run this again with FORCE=1."; exit 1; }
  day=""
fi

body="Resident $version, as shipped on the App Store${day:+ on $day}.

${notes:+$notes

}[Download on the App Store]($link) · built from $short"

git tag -a "$tag" "$commit" -m "Resident $version, as shipped on the App Store" || exit 1
git push -q origin "$tag" || { git tag -d "$tag" >/dev/null; echo "The tag could not be pushed, so it was not kept."; exit 1; }
gh release create "$tag" --verify-tag --title "Resident $version" --notes "$body" --generate-notes \
  || { echo "The tag $tag is on GitHub, without a release. Make one with: gh release create $tag --verify-tag"; exit 1; }
