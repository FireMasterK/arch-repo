#!/usr/bin/env bash
# Publish the freshly built packages to an S3-compatible bucket.
#
# The bucket doubles as a pacman repository:
#   Server = https://<cdn-or-bucket>/<prefix>
#
# Environment:
#   S3_BUCKET          - target bucket (required unless DRY_RUN=1)
#   S3_ENDPOINT        - S3 endpoint URL; empty means AWS (default: none)
#   S3_REGION          - region/signing region (default: us-east-1)
#   S3_PREFIX          - key prefix inside the bucket (default: "")
#   S3_ADDRESSING_STYLE- "path" or "virtual" (default: path for custom endpoints)
#   CLOUDFRONT_DISTRIBUTION_ID - optional; invalidated after the db changes
#   REPO_DB            - pacman db name (default: arch-repo)
#   KEEP_VERSIONS      - package versions to retain per package (default: 3)
#   REMOVED            - space separated package names to remove from the
#                        repository: their db entries and published files
#   DRY_RUN            - "1" to build the db locally without touching S3
#   AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY - credentials for the upload
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${GITHUB_WORKSPACE:-$(cd -- "$here/.." && pwd)}
# shellcheck source=lib.sh
source "$here/lib.sh"

db=${REPO_DB:-arch-repo}
keep=${KEEP_VERSIONS:-3}
bucket=${S3_BUCKET:-}
prefix=${S3_PREFIX:-}
dry_run=${DRY_RUN:-0}
removed=()
if [[ -n ${REMOVED:-} ]]; then
  read -r -a removed <<<"$REMOVED"
fi

# Object keys in the repo root are flat; a prefix keeps the URL tidy.
prefix=${prefix#/}
prefix=${prefix%/}
[[ -n $prefix ]] && prefix="$prefix/"
base="s3://${bucket}/${prefix}"

art=$root/_artifacts
# Packages rebuilt by the smoke-test retry live in their own artifact, so they
# can supersede the original build of the same package.
retry=$root/_retry
# Dependency sets that a passing re-check proved still work; the publish job is
# the only writer, so it records them on the branch.
verified=$root/_verified
repo=$root/_repo

if [[ $dry_run != 1 ]]; then
  [[ -n $bucket ]] || die 'S3_BUCKET is required'
  command -v aws >/dev/null || die 'the aws CLI is required'
fi

shopt -s nullglob

# The smoke job also re-checks already published builds. When they all still
# start (or nothing could be rebuilt) this run has nothing new to ship.
mkdir -p "$art"
if [[ -d ${retry:-} ]]; then
  log 'using rebuilt packages from the smoke-test retry'
  cp -f "$retry"/PKGBUILD.* "$retry"/SRCINFO.* "$art"/ 2>/dev/null
  cp -f "$retry"/*.pkg.tar.zst "$art"/ 2>/dev/null
fi

if ! compgen -G "$art/*.pkg.tar.zst" >/dev/null; then
  if [[ ${EXPECT_ARTIFACTS:-true} == true ]]; then
    die "no packages found in $art"
  fi
  if ((${#removed[@]} == 0)); then
    log 'nothing to publish'
    # A re-check that passed still has something to record: without it the plan
    # job would re-check the same dependency drift on every run until the package
    # is rebuilt for another reason.
    sync_verified "$verified" "$root"
    commit_packages "$root"
    exit 0
  fi
  log "no packages to publish; removing from the repository: ${removed[*]}"
fi

# Records of re-checks that passed alongside packages being published here.
sync_verified "$verified" "$root"

rm -rf "$repo"
mkdir -p "$repo"

# Restore the PKGBUILDs / .SRCINFO files that the build jobs produced.
for file in "$art"/PKGBUILD.*; do
  pkg=${file##*.}
  cp -f "$file" "$root/packages/$pkg/PKGBUILD"
  cp -f "$art/SRCINFO.$pkg" "$root/packages/$pkg/.SRCINFO"
done

for file in "$art"/*.pkg.tar.zst; do
  mv -f "$file" "$repo/"
done
if ! compgen -G "$repo/*.pkg.tar.zst" >/dev/null && ((${#removed[@]} == 0)); then
  die "no packages found in $art"
fi

# A package can be staged twice: the original build and a rebuild from the smoke
# retry. Keep the highest pkgrel of each pkgver so the database never lists both.
python3 - "$repo" <<'PY'
import pathlib
import re
import sys

repo = pathlib.Path(sys.argv[1])
PATTERN = re.compile(
    r"^(?P<name>.+)-(?P<ver>[^-]+)-(?P<rel>[0-9]+)-(?P<arch>[^-]+)\.pkg\.tar\.zst$"
)

# Group by name + pkgver; a rebuild keeps the upstream version and bumps pkgrel.
groups = {}
for path in repo.glob("*.pkg.tar.zst"):
    match = PATTERN.match(path.name)
    if not match:
        continue  # Unrecognised name: leave it alone rather than guess.
    key = (match["name"], match["ver"])
    groups.setdefault(key, []).append((int(match["rel"]), path))

for (name, ver), items in groups.items():
    if len(items) < 2:
        continue
    items.sort()
    kept = items[-1]
    for rel, path in items[:-1]:
        print(f"superseded: {path.name} (kept {kept[1].name} for {name} {ver})")
        path.unlink()
PY

# Record the libraries the binary actually links, resolved to the package that
# ships each one. Drift then tracks what the app loads instead of everything its
# declared dependencies pull in: a CA bundle is data, not a link, so it never
# appears here. The file database is downloaded once per publish run.
file_db_ready=false
record_link_env() {
  local pkg=$1 dir=$2 file=$3 sonames map
  rm -f "$dir/link-env.txt"
  sonames=$(python3 "$here/link-audit.py" --sonames --tarball "$file" \
    "$root" "$dir" "$pkg" 2>/dev/null) || return 0
  [[ -n $sonames ]] || return 0
  if ! $file_db_ready; then
    pacman -Fy >/dev/null 2>&1 || return 0
    file_db_ready=true
  fi
  # shellcheck disable=SC2086
  # A soname the file database does not know must not discard the whole map, so
  # pacman's status is dropped before the pipeline is read.
  map=$({ pacman -F $sonames 2>/dev/null || true; } | awk '
    /^[^ \t]/ { pkg = $1; sub(/^[^\/]*\//, "", pkg); next }
    /^[ \t]/  { path = $1; n = split(path, a, "/"); base = a[n];
                if (path == "usr/lib/" base) print base "\t" pkg }
  ')
  [[ -n $map ]] || return 0
  printf '%s\n' "$map" >"$dir/link-env.txt"
  log "recorded the linked libraries of $pkg ($(wc -l <"$dir/link-env.txt") sonames)"
}

# Record what each source package was built against: `.BUILDINFO` lists the
# packages present at build time. The smoke job compares this with the current
# repositories and only re-checks the published build when something moved.
# Binary repacks cannot be rebuilt, so they are not tracked.
for dir in "$root"/packages/*/; do
  pkg=$(basename "$dir")
  builds_from_source "$root" "$pkg" || continue
  name=$(sed -n 's/^pkgname = //p' "$dir/.SRCINFO" 2>/dev/null | head -n 1)
  [[ -n $name ]] || continue
  file=$(newest_package_file "$repo" "$name")
  [[ -n $file ]] || continue
  tmp=$(mktemp)
  bsdtar -xOf "$file" .BUILDINFO 2>/dev/null | grep '^installed = ' >"$tmp" || true
  if [[ -s $tmp ]]; then
    mv -f "$tmp" "$dir/build-env.txt"
    # A new build starts from a fresh baseline, so what a previous re-check
    # verified about the build it replaces no longer applies.
    rm -f "$dir/smoke-verified.txt"
    log "recorded the build environment of $pkg ($(wc -l <"$dir/build-env.txt") packages)"
    record_link_env "$pkg" "$dir" "$file"
  else
    rm -f "$tmp"
    log "warning: $pkg has no .BUILDINFO, cannot track its dependencies"
  fi
done

# S3 clients need explicit configuration for non-AWS endpoints.
if [[ $dry_run != 1 ]]; then
  export AWS_DEFAULT_REGION=${S3_REGION:-us-east-1}
  export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
  export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
  addressing=${S3_ADDRESSING_STYLE:-path}
  # --endpoint-url is accepted by both `aws s3` and `aws s3api`; --only-show-errors
  # is only valid on the `s3` subcommands, so it is passed explicitly there.
  aws_opts=()
  [[ -n ${S3_ENDPOINT:-} ]] && aws_opts+=(--endpoint-url "${S3_ENDPOINT%/}")
  # Keep the CLI config out of the user's ~/.aws; _repo is scratch space.
  export AWS_CONFIG_FILE=$repo/.aws-config
  aws configure set default.s3.addressing_style "$addressing"

  # A source package that was not rebuilt here still needs a baseline, otherwise
  # it stays untracked until its next upstream release. Read the .BUILDINFO of
  # the copy that is already in the bucket.
  for dir in "$root"/packages/*/; do
    pkg=$(basename "$dir")
    builds_from_source "$root" "$pkg" || continue
    [[ -f $dir/build-env.txt ]] && continue
    name=$(sed -n 's/^pkgname = //p' "$dir/.SRCINFO" 2>/dev/null | head -n 1)
    [[ -n $name ]] || continue
    # No match is normal: the package is not in the bucket yet, so it stays
    # untracked until its next build. The trailing `|| true` keeps pipefail
    # from turning that empty grep result into a fatal error and aborting the
    # first publish against an empty bucket.
    key=''
    while IFS= read -r candidate; do
      [[ -n $candidate ]] || continue
      package_filename_matches "${candidate##*/}" "$name" || continue
      if [[ -z $key ]] || [[ $(printf '%s\n' "$key" "$candidate" | sort -V | tail -n 1) == "$candidate" ]]; then
        key=$candidate
      fi
    done < <(aws s3api list-objects-v2 "${aws_opts[@]}" --bucket "$bucket" \
      --prefix "$prefix$name-" --query 'Contents[].Key' --output text 2>/dev/null |
      tr '\t' '\n' || true)
    [[ -n $key ]] || continue
    tmp=$(mktemp -d)
    if aws s3 cp "${aws_opts[@]}" --only-show-errors "s3://$bucket/$key" \
      "$tmp/package.pkg.tar.zst" >/dev/null 2>&1 &&
      bsdtar -xOf "$tmp/package.pkg.tar.zst" .BUILDINFO 2>/dev/null |
      grep '^installed = ' >"$tmp/baseline" &&
      [[ -s $tmp/baseline ]]; then
      mv -f "$tmp/baseline" "$dir/build-env.txt"
      log "$pkg: recorded the build environment of the published $key"
      record_link_env "$pkg" "$dir" "$tmp/package.pkg.tar.zst"
    fi
    rm -rf "$tmp"
  done
fi

# repo-add merges into an existing database, but only needs the db itself (not
# the old package files). Without this, every publish would drop packages that
# were not part of this build batch.
if [[ $dry_run != 1 ]]; then
  for asset in "$db.db" "$db.files"; do
    if aws s3api head-object "${aws_opts[@]}" --bucket "$bucket" --key "$prefix$asset" >/dev/null 2>&1; then
      log "fetching current $asset from S3"
      aws s3 cp "${aws_opts[@]}" --only-show-errors "$base$asset" "$repo/$asset.tar.gz" >/dev/null ||
        die "failed to download $asset"
    fi
  done
fi

# Deleting a package directory removes its entry from the restored database.
# repo-remove keeps the files database in sync, and a package that is already
# absent is only a warning: the push may race a publish that shipped it.
if ((${#removed[@]})) && [[ $dry_run != 1 ]]; then
  if [[ -f $repo/$db.db.tar.gz ]]; then
    log "removing from the database: ${removed[*]}"
    for name in "${removed[@]}"; do
      repo-remove --nocolor "$repo/$db.db.tar.gz" "$name" >/dev/null ||
        log "warning: $name: not in the published database"
    done
  else
    log 'the repository has no database yet; nothing to remove from it'
  fi
fi

if compgen -G "$repo/*.pkg.tar.zst" >/dev/null; then
  log "creating $db database"
  repo-add --nocolor "$repo/$db.db.tar.gz" "$repo"/*.pkg.tar.zst >/dev/null
fi

# Pacman asks for the literal arch-repo.db / arch-repo.files names.
if [[ -f $repo/$db.db.tar.gz ]]; then
  rm -f "$repo/$db.db" "$repo/$db.files"
  cp "$repo/$db.db.tar.gz" "$repo/$db.db"
  cp "$repo/$db.files.tar.gz" "$repo/$db.files"
  rm -f "$repo/$db.db.tar.gz" "$repo/$db.files.tar.gz" \
    "$repo/$db.db.tar.gz.old" "$repo/$db.files.tar.gz.old"
fi

if [[ $dry_run == 1 ]]; then
  log "dry run complete; repository contents:"
  ls -lh "$repo"
  exit 0
fi

# Packages first: the database must never reference a missing object.
log "uploading packages to $base"
for file in "$repo"/*.pkg.tar.zst; do
  aws s3 cp "${aws_opts[@]}" --only-show-errors "$file" "$base$(basename "$file")" \
    --content-type application/octet-stream \
    --cache-control 'public, max-age=31536000, immutable' >/dev/null
done

# The db changes on every publish, so keep its TTL short for CDN clients.
log "uploading database and signatures"
for file in "$repo"/*.sig "$repo/$db.db" "$repo/$db.files"; do
  [[ -f $file ]] || continue
  cache='public, max-age=60'
  case $file in
  *.sig) type=application/pgp-signature ;;
  *) type=application/gzip ;;
  esac
  aws s3 cp "${aws_opts[@]}" --only-show-errors "$file" "$base$(basename "$file")" \
    --content-type "$type" --cache-control "$cache" >/dev/null
done

if [[ -n ${CLOUDFRONT_DISTRIBUTION_ID:-} ]]; then
  log 'invalidating the CDN cache'
  aws cloudfront create-invalidation \
    --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" \
    --paths "/${prefix}${db}.db" "/${prefix}${db}.files" >/dev/null ||
    log 'warning: CDN invalidation failed; clients may see a stale database briefly'
fi

# Delete the files of a removed package only after the updated database is
# uploaded: a client holding the previous db (cached for up to 60 seconds) must
# not hit a missing object in the window before it refreshes.
for name in "${removed[@]}"; do
  [[ -n $name ]] || continue
  log "removing published files of $name"
  if ! keys=$(aws s3api list-objects-v2 "${aws_opts[@]}" --bucket "$bucket" \
    --prefix "$prefix$name-" --query 'Contents[].Key' --output text 2>/dev/null); then
    log "warning: $name: could not list its published files"
    continue
  fi
  while IFS= read -r key; do
    [[ -n $key ]] || continue
    package_filename_matches "${key##*/}" "$name" || continue
    log "removing object: $key"
    aws s3 rm "${aws_opts[@]}" --only-show-errors "s3://$bucket/$key" >/dev/null
  done < <(printf '%s\n' "$keys" | tr '\t' '\n')
done

# Keep only the newest $keep versions of each package; old objects are only
# useful for downgrades and they cost storage.
log "pruning to $keep versions per package"
assets_json=$root/.s3-objects.json
aws s3api list-objects-v2 "${aws_opts[@]}" --bucket "$bucket" \
  --prefix "$prefix" --output json >"$assets_json"

delete_list=$root/.s3-delete.txt
python3 - "$assets_json" "$keep" "$db" "$prefix" >"$delete_list" <<'PY'
import json
import pathlib
import re
import sys

objects_file, keep, db, prefix = (
    sys.argv[1],
    int(sys.argv[2]),
    sys.argv[3],
    sys.argv[4],
)
contents = json.loads(pathlib.Path(objects_file).read_text()).get("Contents", [])
PATTERN = re.compile(
    r"^(?P<name>.+)-(?P<ver>[^-]+)-(?P<rel>[0-9]+)-(?P<arch>[^-]+)\.pkg\.tar\.zst$"
)

groups = {}
for obj in contents:
    key = obj["Key"]
    name = key[len(prefix) :] if key.startswith(prefix) else key
    if "/" in name or name.startswith(db + "."):
        continue
    # Anything that is not a package filename is left untouched.
    match = PATTERN.match(name)
    if not match:
        continue
    groups.setdefault(match["name"], []).append((obj["LastModified"], key))

for items in groups.values():
    items.sort(reverse=True)
    for _, key in items[keep:]:
        print(key)
PY

while IFS= read -r key; do
  [[ -n $key ]] || continue
  log "pruning old object: $key"
  aws s3 rm "${aws_opts[@]}" --only-show-errors "s3://$bucket/$key" >/dev/null
done <"$delete_list"

rm -f "$assets_json" "$delete_list"

# Commit the refreshed PKGBUILDs and baselines so the repo records what was
# shipped. Untracked files count too: a baseline is new the first time.
commit_packages "$root"

if [[ -n ${S3_PUBLIC_BASE_URL:-} ]]; then
  log "published to ${S3_PUBLIC_BASE_URL%/}/"
else
  log 'published'
fi
