#!/usr/bin/env bash
# Homebrew cask (ensky0/homebrew-tildaz 의 Casks/tildaz.rb) 를 한 릴리즈 판으로 갱신한다 (#921).
#
# 하는 일
#   1. GitHub Release 의 macOS dmg `.sha256` 을 받는다.
#   2. 같은 폴더의 `tildaz.rb` 틀에 판 · sha256 을 채운다. 틀 머리의 `#` 주석은 지운다.
#   3. `ruby -c` 로 문법을 본다 (ruby 가 있을 때).
#   4. tap 저장소를 받아 `Casks/tildaz.rb` 를 바꾸고 커밋 · push 한다.
#
# 사용법
#   dist/macos/homebrew/update.sh --version 0.11.2 [--dry-run]
#
#   --dry-run  push 하지 않는다. 커밋할 diff 만 보여 준다. 키가 없어도 돈다 (받기는 익명 https).
#
# 환경 변수
#   TAP_SSH_KEY_FILE  push 에 쓸 개인 키 파일 (tap 저장소의 쓰기 deploy key). 없으면 ssh 기본 설정.
#
# 정식 판만 받는다 — `-dev.N` 같은 prerelease 를 Homebrew 사용자에게 보내지 않는다.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/tildaz.rb"

REPO_URL="https://github.com/ensky0/tildaz"
TAP_PULL="https://github.com/ensky0/homebrew-tildaz.git"
TAP_PUSH="git@github.com:ensky0/homebrew-tildaz.git"
CASK_PATH="Casks/tildaz.rb"
# GitHub 이 `GET /meta` 의 ssh_keys 로 알리는 ed25519 키 (2026-12-11 받음). 키가 바뀌면
# push 가 멈춰요 — https://api.github.com/meta 를 다시 보고 이 줄을 고쳐요.
GITHUB_HOST_KEY="github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
COMMIT_NAME="ensky0"
COMMIT_EMAIL="ensky0@gmail.com"

VERSION=""
DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) sed -n '2,/^$/s/^# \?//p' "$0"; exit 0 ;;
        *) echo "ERROR: unknown option '$1'" >&2; exit 2 ;;
    esac
done

VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: --version must be a release version like 0.11.2 (got '$VERSION')." >&2
    echo "       Prereleases are not published to Homebrew." >&2
    exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/tildaz-brew.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# 1. sha256
url="$REPO_URL/releases/download/v$VERSION/tildaz-v$VERSION-macos.dmg.sha256"
line="$(curl -fsSL --retry 3 "$url")"
SHA="${line%% *}"
if [[ ! "$SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: bad checksum file at $url: '$line'" >&2
    exit 1
fi
echo "sha256 dmg $SHA"

# 2. cask — 틀 머리의 주석 줄 (첫 `cask` 줄 앞) 을 지운다.
sed -e '/^cask /,$!d' \
    -e "s|@VERSION@|$VERSION|" \
    -e "s|@SHA256@|$SHA|" \
    "$TEMPLATE" > "$WORK/tildaz.rb"
if grep -n '@[A-Z0-9_]*@' "$WORK/tildaz.rb"; then
    echo "ERROR: unfilled placeholder in the cask" >&2
    exit 1
fi

# 3. 문법
if command -v ruby >/dev/null; then
    ruby -c "$WORK/tildaz.rb" >/dev/null
    echo "ruby syntax ok"
else
    echo "ruby not found — syntax check skipped"
fi

# 4. tap 저장소
printf '%s\n' "$GITHUB_HOST_KEY" > "$WORK/known_hosts"
SSH_CMD="ssh -o UserKnownHostsFile=$WORK/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes"
if [[ -n "${TAP_SSH_KEY_FILE:-}" ]]; then
    SSH_CMD="$SSH_CMD -i $TAP_SSH_KEY_FILE -o IdentitiesOnly=yes"
fi
export GIT_SSH_COMMAND="$SSH_CMD"

git clone -q "$TAP_PULL" "$WORK/tap"
cd "$WORK/tap"
cp "$WORK/tildaz.rb" "$CASK_PATH"
git add "$CASK_PATH"

if git diff --cached --quiet; then
    echo "Homebrew cask is already at $VERSION — nothing to push."
    exit 0
fi

git -c user.name="$COMMIT_NAME" -c user.email="$COMMIT_EMAIL" \
    commit -q -m "Update TildaZ to $VERSION"
git --no-pager show --stat --format='%h %an <%ae>%n%s' HEAD

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "--- dry run: not pushed. Diff:"
    git --no-pager show --format= HEAD
    exit 0
fi
git push -q "$TAP_PUSH" HEAD:main
echo "pushed the TildaZ $VERSION cask to ensky0/homebrew-tildaz"
