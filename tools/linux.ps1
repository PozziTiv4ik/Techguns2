param(
    [switch] $Setup,
    [switch] $NoServers,
    [string] $Distribution = 'Ubuntu-24.04'
)
# Linux verification on this PC in WSL; GitHub Actions is not used.
#   -Setup      once: Temurin JDK 25 from packages.adoptium.net (python3 comes with Ubuntu)
#   (default)   Python checks, gradlew build and four of the five GameTest servers in turn;
#               runGameTestServer does not fit this WSL's memory and stays in the Windows set
#   -NoServers  Python checks and gradlew build only
# HEAD of this checkout with its uncommitted tracked changes is cloned to /root/techguns on
# Linux's own disk; untracked files join after git add. Step logs: /root/techguns/.tools/linux-logs.
# Heavy work waits for /root/heavy.lock, shared by every project in this Ubuntu.
$ErrorActionPreference = 'Stop'
$taskRoot = Split-Path -Parent $PSScriptRoot
$taskMode = if ($Setup) { 'setup' } elseif ($NoServers) { 'build' } else { 'full' }
$taskCommit = ''
$taskSource = ''
if (-not $Setup) {
    Push-Location -LiteralPath $taskRoot
    try {
        $taskHead = (git rev-parse HEAD).Trim()
        $taskGitDir = (git rev-parse --path-format=absolute --git-common-dir).Trim()
        # A snapshot commit object of tracked changes; refs, index and files stay as they are.
        $taskCommit = "$(git stash create)".Trim()
        if ($taskCommit) { Write-Host "Checking HEAD $taskHead with its uncommitted tracked changes (snapshot $taskCommit)." }
        else { $taskCommit = $taskHead }
        $taskUntracked = @(git ls-files --others --exclude-standard)
        if ($taskUntracked.Count) { Write-Warning "Not checked until added with git add: $($taskUntracked -join ', ')" }
    } finally { Pop-Location }
    if ($taskGitDir -notmatch '^([A-Za-z]):[\\/](.*)$') { throw "Cannot map $taskGitDir into WSL." }
    $taskSource = '/mnt/' + $Matches[1].ToLowerInvariant() + '/' + ($Matches[2] -replace '\\', '/')
}

$taskBash = @'
set -euo pipefail
mode="$1"; source="$2"; commit="$3"
jdk=/usr/lib/jvm/temurin-25-jdk-amd64

if [ "$mode" = setup ]; then
  . /etc/os-release
  export DEBIAN_FRONTEND=noninteractive
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://packages.adoptium.net/artifactory/api/gpg/key/public | gpg --dearmor --yes -o /etc/apt/keyrings/adoptium.gpg
  echo "deb [signed-by=/etc/apt/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb $VERSION_CODENAME main" > /etc/apt/sources.list.d/adoptium.list
  apt-get -o DPkg::Lock::Timeout=600 update
  apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends temurin-25-jdk
  "$jdk/bin/java" -version
  python3 --version
  exit 0
fi

[ -x "$jdk/bin/javac" ] || { echo 'JDK 25 is missing: run tools/linux.ps1 -Setup' >&2; exit 2; }

if [ -z "${HEAVY_LOCK_HELD:-}" ]; then
  flock -n /root/heavy.lock true || echo 'Waiting for /root/heavy.lock (another heavy check runs)...'
  # The run gets its own memory group, so JVMs size their heaps to it. 5 GB, not 4: the first build
  # for a NeoForm version runs its decompiler with a fixed -Xmx4g (later builds take it from the cache).
  HEAVY_LOCK_HELD=1 exec flock /root/heavy.lock systemd-run --scope --quiet -p MemoryMax=5G -p MemorySwapMax=2G bash "$0" "$@"
fi

export JAVA_HOME="$jdk" PATH="$jdk/bin:$PATH"
# No daemon outlives the run; Gradle JVM 1.5 GB, two workers.
export GRADLE_OPTS="-Dorg.gradle.daemon=false -Dorg.gradle.jvmargs=-Xmx1536m -Dorg.gradle.workers.max=2"
work=/root/techguns
rm -rf "$work"
git -c safe.directory='*' clone --quiet --shared --no-checkout "$source" "$work"
cd "$work"
git -c advice.detachedHead=false checkout --quiet --detach "$commit"
logs="$work/.tools/linux-logs"; mkdir -p "$logs"
echo "Tree of $(git rev-parse HEAD) in $work, $(java -version 2>&1 | head -1), $(python3 --version)"

tree_rss() { ps -eo pid=,ppid=,rss= | awk -v root="$1" '{p[$1]=$2; r[$1]=$3} END {t[root]=1; c=1; while (c) {c=0; for (k in p) if (!(k in t) && (p[k] in t)) {t[k]=1; c=1}} for (k in t) s+=r[k]; print s+0}'; }
peak_file=$(mktemp); echo 0 > "$peak_file"; main=$$
( peak=0; while :; do v=$(tree_rss "$main"); if [ "$v" -gt "$peak" ]; then peak=$v; echo "$peak" > "$peak_file"; fi; sleep 2; done ) &
sampler=$!
started=$SECONDS
finish() { code=$?; kill "$sampler" 2>/dev/null || true; echo "== Peak memory of the run: $(( $(cat "$peak_file") / 1024 )) MB of processes, $(( $(cat "/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)/memory.peak" 2>/dev/null || echo 0) / 1048576 )) MB of the 5120 MB group with file cache; total $((SECONDS - started)) s; exit code $code"; rm -f "$peak_file"; }
trap finish EXIT
trap 'exit 143' TERM INT
number=0
step() {
  local name="$1" t0=$SECONDS; shift; number=$((number + 1))
  local log="$logs/$(printf '%02d' $number)-$name.log"
  echo "== $name"
  set +e; "$@" > "$log" 2>&1; local code=$?; set -e
  grep -E 'GAME TESTS COMPLETE|required tests passed|tests? (failed|passed)|^Ran |^OK|FAILED|BUILD (SUCCESSFUL|FAILED)|Error|Exception' "$log" | grep -v -E '^\s+at ' | tail -n 12 || true
  [ "$code" -eq 0 ] || { echo "== $name: FAILED (exit $code) in $((SECONDS - t0)) s, log $log"; exit "$code"; }
  # A GameTest server can end with exit code 0 after an OutOfMemoryError: demand its summary line.
  if [[ "$name" == run*Server ]] && { ! grep -aqE 'All [0-9]+ required tests passed' "$log" || grep -aq OutOfMemoryError "$log"; }; then
    echo "== $name: FAILED (no 'required tests passed' line or an OutOfMemoryError) in $((SECONDS - t0)) s, log $log"; exit 1
  fi
  echo "== $name: passed in $((SECONDS - t0)) s, log $log"
}

step audit-legacy python3 tools/audit_legacy.py --check
step weapon-content python3 tools/generate_weapon_content.py --check
step python-tests python3 -m unittest discover -s tools/tests -v
step verify-resources python3 tools/verify_resources.py
step build ./gradlew build --no-daemon --console=plain
[ "$mode" = full ] || exit 0
# runGameTestServer (2427 tests) is not run here: on 2026-12-01 it ran out of heap at 1.25, 2.75 and
# 3.75 GB, more than this 6 GB WSL can hold. It runs in the Windows set (tools/dev.ps1).
echo '== runGameTestServer: not run in WSL (needs more than 3.75 GB of heap), run it on Windows'
for task in runOreWorldTestServer runChemistryTestServer runGridWorldTestServer runGridAlternateTestServer; do
  step "$task" ./gradlew ":neoforge-26.2:$task" --no-daemon --console=plain
done
'@

$taskEncoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($taskBash -replace "`r", '')))
$taskCommand = "echo $taskEncoded | base64 -d > /tmp/techguns-linux.sh && bash /tmp/techguns-linux.sh '$taskMode' '$taskSource' '$taskCommit'"
$taskPreviousUtf8 = $env:WSL_UTF8
$env:WSL_UTF8 = '1'
try {
    & wsl.exe -d $Distribution -u root -- bash -c $taskCommand
    $taskExitCode = $LASTEXITCODE
} finally { $env:WSL_UTF8 = $taskPreviousUtf8 }
if ($taskExitCode -eq 0 -and -not $Setup) {
    Write-Host "Linux verification passed for $taskHead$(if ($taskCommit -ne $taskHead) { ' with uncommitted changes' }). Logs: \\wsl.localhost\$Distribution\root\techguns\.tools\linux-logs"
}
exit $taskExitCode
