#!/bin/bash
# Integration test: runs the real engine and status endpoint against a fake 4-disk array.
#   - stub df: fixed disk sizes, "used" = du of each fake disk directory
#   - covers: CRLF share configs, share exclusions, collisions, hardlink and in-progress skips,
#     plan / run, real rsync moves, pause / resume / stop, abort, status.php JSON
# Usage: bash tests/engine_test.sh      (needs bash, rsync, php, python3)
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
PLUG=$REPO/source/usr/local/emhttp/plugins/rebalance
ENGINE=$PLUG/scripts/rebalance.sh
STATUS=$PLUG/include/status.php
SCRIPT=$PLUG/include/script.php
T=$(mktemp -d)
trap 'pkill -f "$T" 2>/dev/null; rm -rf "$T"' EXIT
FAILS=0

pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
st() { sed -n "s/^$1=//p" "$T/run/status" 2>/dev/null; }
started() { for _ in $(seq 40); do [[ -n $(st state) ]] && return; sleep 0.25; done; }   # status is written after the engine clears the control file

make_fixture() {
  rm -rf "$T/mnt" "$T/run" "$T/sizes" "$T/cfg" "$T/bin" "$T/notify.log" "$T/zfs"
  mkdir -p "$T/bin" "$T/sizes" "$T/run" "$T/cfg/shares" "$T/zfs"
  : > "$T/mounts"   # the mount table the engine and status.php read: no ZFS disks unless zfs_disks adds them
  cat > "$T/bin/df" <<EOF
#!/bin/bash
fields=""; paths=()
for a in "\$@"; do case \$a in -k) ;; --output=*) fields=\${a#--output=};; *) paths+=("\$a");; esac; done
IFS=, read -ra F <<< "\$fields"; echo "\${F[*]}"
for p in "\${paths[@]}"; do
  d=\${p##*/}; size=\$(cat "$T/sizes/\$d"); used=\$(du -sk "\$p" | cut -f1); avail=\$((size - used)); row=()
  # a ZFS disk: df sees only the empty pool root dataset - size = free space, used ~0 (128 KiB on a real
  # 12 TB disk, a rounding error there, but not on these ~2 MiB fake disks)
  [[ -e "$T/zfs/\$d" ]] && { used=0; size=\$avail; }
  for f in "\${F[@]}"; do case \$f in target) row+=("\$p");; size) row+=("\$size");; used) row+=("\$used");; avail) row+=("\$avail");; esac; done
  echo "\${row[*]}"
done
EOF
  chmod +x "$T/bin/df"
  cat > "$T/bin/zfs" <<EOF
#!/bin/bash
# zfs list -Hp -o <name,used,avail> <pool>...   -> bytes, used counting the child datasets
# zfs list -H -o name <pool>/<share>            -> exists if created (or registered in \$T/zfs/child)
# zfs list -H -t snapshot -o name -r <pool>
# zfs create <pool>/<share>                     -> mounts it at \$T/mnt/<pool>/<share>; logged to \$T/zfs/create.log
[[ -e "$T/zfs/broken" ]] && { echo "zfs: broken" >&2; exit 1; }
if [[ \$1 == create ]]; then
  echo "\$2" >> "$T/zfs/create.log"; [[ -e "$T/zfs/nocreate" ]] && { echo "cannot create '\$2'" >&2; exit 1; }
  mkdir -p "$T/zfs/child/\$2" "$T/mnt/\$2"; exit 0
fi
cols=""; type=""; ds=(); shift   # past "list"
while ((\$#)); do case \$1 in -o) cols=\$2; shift;; -t) type=\$2; shift;; -*) ;; *) ds+=("\$1");; esac; shift; done
for d in "\${ds[@]}"; do
  if [[ \$type == snapshot ]]; then [[ -e "$T/zfs/\$d.snap" ]] && echo "\$d@auto-1"; continue; fi
  if [[ \$d == */* ]]; then [[ -d "$T/zfs/child/\$d" ]] && { echo "\$d"; continue; }; echo "cannot open '\$d': dataset does not exist" >&2; exit 1; fi
  [[ -e "$T/zfs/\$d" && ! -e "$T/zfs/broken-\$d" ]] || { echo "cannot open '\$d': dataset does not exist" >&2; exit 1; }
  used=\$(du -sk "$T/mnt/\$d" | cut -f1); size=\$(cat "$T/sizes/\$d"); row=()
  IFS=, read -ra C <<< "\$cols"
  for c in "\${C[@]}"; do case \$c in name) row+=("\$d");; used) row+=(\$((used * 1024)));; avail) row+=(\$(((size - used) * 1024)));; esac; done
  (IFS=\$'\t'; echo "\${row[*]}")
done
EOF
  chmod +x "$T/bin/zfs"
  printf '#!/bin/bash\necho "$*" >> "%s/notify.log"\n' "$T" > "$T/bin/notify"; chmod +x "$T/bin/notify"   # records each notify call: ... -i <level>
  local M=$T/mnt
  mk() { mkdir -p "$M/$1/$2"; dd if=/dev/urandom of="$M/$1/$2/data.bin" bs=4k count=$(( $3 / 4 )) status=none; }
  echo 2000 > "$T/sizes/disk1"; echo 2000 > "$T/sizes/disk2"; echo 4000 > "$T/sizes/disk3"; echo 4000 > "$T/sizes/disk4"
  mk disk1 "tv/Show A (2001)" 600; mk disk1 "tv/Show B" 500; mk disk1 "movies/Movie One (2020)" 400; mk disk1 "movies/Movie Two" 300
  mk disk2 "movies/Movie Three" 400; mk disk2 "tv/Show A (2001)" 40
  mk disk3 "tv/Show C" 700; mk disk3 "movies/Movie Four" 500; touch "$M/disk3/movies/Movie Four/ep.part"
  mk disk4 "tv/Show D" 800
  mkdir -p "$M/disk1/downloads"; ln "$M/disk1/movies/Movie Two/data.bin" "$M/disk1/downloads/seed.bin"
  if [[ ${1:-} == extra ]]; then
    for i in 5 6 7 8; do mk disk1 "movies/Small $i" 100; done
  fi
  find "$M" -exec touch -h -d '2 hours ago' {} +
  printf 'mdState="STARTED"\nmdResyncPos="0"\nmd_write_method="1"\n' > "$T/var.ini"
  printf 'shareUserInclude=""\r\nshareUserExclude=""\r\n' > "$T/cfg/share.cfg"          # Unraid writes CRLF
  printf 'shareInclude=""\r\nshareExclude="disk4"\r\n' > "$T/cfg/shares/tv.cfg"
  printf 'TOLERANCE_PCT="5"\nMIN_FREE_GB="0"\nSKIP_RECENT_MIN="15"\nNOTIFY="false"\r\n' > "$T/rb.cfg"
}

zfs_disks() {  # mount each named fake disk as the root dataset of a ZFS pool of the same name, as Unraid does
  local d
  for d in "$@"; do printf '%s %s zfs rw,xattr,posixacl 0 0\n' "$d" "$T/mnt/$d" >> "$T/mounts"; touch "$T/zfs/$d"; done
}

export RB_MNT=$T/mnt RB_RUN=$T/run RB_LOG=$T/rb.log RB_VAR_INI=$T/var.ini RB_SHARE_CFG=$T/cfg RB_CFG=$T/rb.cfg RB_NOTIFY_BIN=$T/bin/notify RB_PROC_MOUNTS=$T/mounts
export PATH=$T/bin:$PATH

echo "== plan (dry run)"
make_fixture
mkdir -p "$T/mnt/disk1/movies/Empty Folder" && touch -h -d '2 hours ago' "$T/mnt/disk1/movies/Empty Folder"   # #7: an empty folder at item depth on the over-full disk, aged like the rest of the fixture
bash "$ENGINE" plan; rc=$?
check "plan exits 0"                         '[[ $rc == 0 ]]'
check "state is planned"                     '[[ $(st state) == planned ]]'
check "one move planned"                     '[[ $(st plan_count) == 1 ]]'
check "hardlinked items left out (2)"        '[[ $(st plan_skipped) == 2 ]]'
check "empty folder is never planned"        '! grep -q "Empty Folder" "$T/run/plan.tsv"'
check "tv never planned onto disk4 (share excluded)" '! grep -P "\tdisk4\ttv/" "$T/run/plan.tsv"'
check "CRLF share config parsed (a plan exists)"     '[[ -s $T/run/plan.tsv ]]'
check "nothing moved by a dry run"           '[[ -d "$T/mnt/disk1/movies/Movie One (2020)" ]]'
cp "$T/run/moves.sh" "$T/dry-moves.sh" 2>/dev/null
guard=$(PATH=/nonexistent /bin/bash "$T/run/moves.sh" 2>&1); grc=$?   # no rsync on PATH: a missing guard still moves nothing
check "dry run writes a move script"         '[[ -s $T/run/moves.sh ]]'
check "move script stops at its review-only guard" '[[ $grc == 1 && $guard == "Review only - start the rebalance from the dashboard" ]]'
check "move script has one rsync line per planned move" '[[ $(grep -c "^rsync " "$T/run/moves.sh" 2>/dev/null) == "$(st plan_count)" ]]'
check "script.php serves the move script"    '[[ -s $T/run/moves.sh && $(php "$SCRIPT" 2>/dev/null) == "$(cat "$T/run/moves.sh")" ]]'

echo "== run"
REAL_RSYNC=$(command -v rsync)
mkdir -p "$T/argv"; rm -f "$T/rsync.argv"
cat > "$T/argv/rsync" <<EOF
#!/bin/bash
# records the argv the engine ran rsync with, one per line, then does the real copy
printf '%s\n' "\${0##*/}" "\$@" >> "$T/rsync.argv"
exec "$REAL_RSYNC" "\$@"
EOF
chmod +x "$T/argv/rsync"
PATH=$T/argv:$PATH bash "$ENGINE" run; rc=$?
check "run exits 0"                          '[[ $rc == 0 ]]'
check "state is done"                        '[[ $(st state) == done ]]'
check "item arrived on disk4"                '[[ -f "$T/mnt/disk4/movies/Movie One (2020)/data.bin" ]]'
check "item gone from disk1"                 '[[ ! -e "$T/mnt/disk1/movies/Movie One (2020)" ]]'
check "run executes the pinned rsync command" '[[ $(cat "$T/rsync.argv" 2>/dev/null) == "$(printf "%s\n" rsync -aHAX --remove-source-files --relative --info=progress2 --no-inc-recursive "$T/mnt/disk1/./movies/Movie One (2020)" "$T/mnt/disk4/")" ]]'
check "empty folder stays on disk1 after the run" '[[ -d "$T/mnt/disk1/movies/Empty Folder" ]]'
while IFS= read -r l; do a=(); eval "a=($l)" 2>/dev/null; printf '%s\n' "${a[@]}"; done < <(grep '^rsync ' "$T/dry-moves.sh" 2>/dev/null) > "$T/script.argv"
check "move script commands are the commands the run executed" '[[ -s $T/script.argv ]] && cmp -s "$T/script.argv" "$T/rsync.argv"'
check "history records the move"             'grep -q "	done	" "$T/run/history.tsv"'
check "pid file cleaned up"                  '[[ ! -f $T/run/pid ]]'
json=$(php "$STATUS")
check "status.php returns valid JSON with state done" \
  'python3 -c "import json,sys; d=json.loads(sys.argv[1]); assert d[\"state\"]==\"done\" and d[\"done\"][\"count\"]==1 and len(d[\"disks\"])==4" "$json"'

echo "== ZFS array disks (df sees only each pool's empty root dataset)"
make_fixture; zfs_disks disk1 disk2 disk3 disk4
RB_PROC_MOUNTS=$T/no-mounts bash "$ENGINE" plan; rc=$?   # sizes from df alone: the reported bug
check "fixture reproduces the bug: df alone plans nothing on ZFS" '[[ $rc == 0 && $(st plan_count) == 0 && $(st msg) == *"already balanced"* ]]'
bash "$ENGINE" plan; rc=$?
d1used=$(du -sk "$T/mnt/disk1" | cut -f1)
check "ZFS dry run plans the same move as on xfs" '[[ $rc == 0 && $(st plan_count) == 1 ]] && grep -qP "^1\t\d+\tdisk1\tdisk4\tmovies/Movie One \(2020\)$" "$T/run/plan.tsv"'
check "ZFS disk size and used come from zfs, not df" 'grep -qP "^disk1\t2000\t$d1used$" "$T/run/start.tsv"'
check "status.php reports ZFS disk size and used from zfs" \
  'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin)[\"disks\"][0]; assert (d[\"name\"],d[\"size\"],d[\"used\"])==(\"disk1\",2000,$d1used), d"'
check "no snapshot warning when the pools have no snapshots" '! grep -q "ZFS snapshots" "$T/rb.log"'
# disk4 has no movies share: the planned move needs a new movies dataset there
check "dry run says which share dataset the run creates" 'grep -q "PLAN  share movies has no dataset on disk4 - the run creates disk4/movies" "$T/rb.log"'
check "dry run creates no dataset" '[[ ! -e $T/zfs/create.log && ! -e $T/mnt/disk4/movies ]]'
check "move script creates the dataset before the first move into it" \
  '[[ $(grep -E "^(zfs|rsync) " "$T/run/moves.sh" | head -1) == "zfs create disk4/movies" && $(grep -c "^zfs create" "$T/run/moves.sh") == 1 ]]'
bash "$ENGINE" run; rc=$?
check "ZFS run moves the item" '[[ $rc == 0 && $(st state) == done && $(st done_count) == 1 && -f "$T/mnt/disk4/movies/Movie One (2020)/data.bin" ]]'
check "the run created disk4/movies as a dataset, once" '[[ $(cat "$T/zfs/create.log" 2>/dev/null) == disk4/movies ]] && grep -q "Created ZFS dataset disk4/movies for share movies on disk4" "$T/rb.log"'

make_fixture; zfs_disks disk1 disk2 disk3 disk4; mkdir -p "$T/zfs/child/disk4/movies"   # the dataset exists but is not mounted
bash "$ENGINE" run; rc=$?
check "an unmounted share dataset on the receiver: move skipped, nothing written" \
  '[[ $rc == 0 && $(st skipped) == 1 && ! -e $T/mnt/disk4/movies ]] && grep -q "	skip	dataset disk4/movies exists but is not mounted	" "$T/run/history.tsv"'
make_fixture extra; zfs_disks disk1 disk2 disk3 disk4; touch "$T/zfs/nocreate"   # extra: several movies items head for disk4
echo 2600 > "$T/sizes/disk1"   # room for the extra items: a pool's free space is never negative
bash "$ENGINE" run; rc=$?
check "a dataset that cannot be created: error logged, move skipped, nothing written" \
  '[[ $rc == 0 && $(st state) == done && $(st skipped) -ge 1 && ! -e $T/mnt/disk4/movies ]] && grep -q "ERROR: could not create ZFS dataset disk4/movies for share movies on disk4: cannot create" "$T/rb.log" && grep -q "	skip	could not create dataset disk4/movies	" "$T/run/history.tsv"'
check "a failed create is tried once, later moves into it skip" \
  '[[ $(grep -c . "$T/zfs/create.log") == 1 && $(grep -c "	skip	could not create dataset disk4/movies	" "$T/run/history.tsv") == $(grep -cP "\tdisk4\tmovies/" "$T/run/plan.tsv") ]]'
make_fixture; bash "$ENGINE" plan
check "a non-ZFS receiver gets no zfs create" '[[ $(st plan_count) == 1 ]] && ! grep -q "zfs create" "$T/run/moves.sh" && ! grep -q "no dataset" "$T/rb.log"'

make_fixture; zfs_disks disk1 disk2 disk3 disk4; touch "$T/zfs/disk1.snap"
bash "$ENGINE" plan; rc=$?
check "a pool with snapshots is warned about" '[[ $rc == 0 ]] && grep -q "WARNING: disk1 has ZFS snapshots" "$T/rb.log" && ! grep -q "WARNING: disk2" "$T/rb.log"'
make_fixture; zfs_disks disk1 disk2 disk3 disk4; touch "$T/zfs/broken-disk3"   # one ZFS disk that zfs cannot size
bash "$ENGINE" plan; rc=$?
check "a ZFS disk that zfs cannot size stops the plan (no df fallback)" \
  '[[ $rc == 1 && $(st state) == error && $(st msg) == "disk3 is ZFS (disk3) but '"'"'zfs list'"'"' cannot size it"* && ! -s $T/run/plan.tsv ]]'
make_fixture; zfs_disks disk1 disk2 disk3 disk4
mkdir -p "$T/brk"; REAL_CAT=$(command -v cat)
cat > "$T/brk/cat" <<EOF
#!/bin/bash
# the engine reads the control file with cat before each move: zfs stops answering for disk4 from then on
[[ \$1 == "$T/run/control" ]] && touch "$T/zfs/broken-disk4"
exec "$REAL_CAT" "\$@"
EOF
chmod +x "$T/brk/cat"
PATH=$T/brk:$PATH bash "$ENGINE" run; rc=$?
check "a ZFS receiver that zfs cannot size before a move stops the run" '[[ $rc == 1 && $(st state) == error && $(st msg) == "disk4 is ZFS"* && ! -e $T/mnt/disk4/movies ]]'

echo "== an item that is its own filesystem (a ZFS child dataset) is left out"
make_fixture
if mount -t tmpfs rbtest "$T/mnt/disk1/movies/Movie One (2020)" 2>/dev/null; then   # needs root with mount rights (docker --privileged)
  dd if=/dev/urandom of="$T/mnt/disk1/movies/Movie One (2020)/data.bin" bs=4k count=100 status=none
  find "$T/mnt/disk1/movies/Movie One (2020)" -exec touch -h -d '2 hours ago' {} +
  bash "$ENGINE" plan; rc=$?
  check "a mount point at item depth is never planned" '[[ $rc == 0 ]] && ! grep -q "Movie One" "$T/run/plan.tsv" && grep -q "PLAN-SKIP.*Movie One (2020)  (ZFS dataset or mount point)" "$T/rb.log"'
  umount "$T/mnt/disk1/movies/Movie One (2020)"
  make_fixture; mkdir -p "$T/mnt/disk1/movies/Movie One (2020)/extras"
  mount -t tmpfs rbtest "$T/mnt/disk1/movies/Movie One (2020)/extras"
  bash "$ENGINE" plan; rc=$?
  check "an item holding a mount point is never planned" '[[ $rc == 0 ]] && ! grep -q "Movie One" "$T/run/plan.tsv" && grep -q "(ZFS dataset or mount point)" "$T/rb.log"'
  umount "$T/mnt/disk1/movies/Movie One (2020)/extras"
else
  echo "  skip  mount-point checks (no mount rights here; run the suite in docker --privileged)"
fi

echo "== dry run on a balanced array"
make_fixture; rm -rf "$T"/mnt/disk*/*               # empty disks: nothing is over target
bash "$ENGINE" plan; rc=$?
check "balanced dry run exits 0"             '[[ $rc == 0 && $(st plan_count) == 0 ]]'
check "balanced dry run says nothing to move" '[[ $(st state) == done && $(st msg) == *"already balanced"* ]]'
check "balanced result is not a warning"     'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"warn\"] is False"'

echo "== dry run with an over-full disk but nothing eligible"
make_fixture
sed -i 's/NOTIFY="false"/NOTIFY="true"/' "$T/rb.cfg"
for d in "$T"/mnt/disk1/*/*/; do touch "$d/x.part"; done    # every item on the donor looks in-progress
bash "$ENGINE" plan; rc=$?
check "stuck dry run plans nothing"          '[[ $rc == 0 && $(st plan_count) == 0 && $(st plan_skipped) -ge 1 ]]'
check "stuck dry run says how many items were left out" '[[ $(st state) == done && $(st msg) == "Nothing can be moved - $(st plan_skipped) item(s) left out"* ]]'
check "stuck dry run sends a warning notification" 'grep -q -- "-i warning" "$T/notify.log"'
check "status.php flags the stuck result as a warning" 'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"warn\"] is True"'

echo "== dry run with an over-full disk but no receiving disk with room"
make_fixture
sed -i 's/MIN_FREE_GB="0"/MIN_FREE_GB="1"/' "$T/rb.cfg"      # 1 GiB free-space floor: no fake disk can receive anything
bash "$ENGINE" plan; rc=$?
check "size-limited dry run explains the limit" '[[ $rc == 0 && $(st plan_count) == 0 && $(st plan_skipped) == 0 && $(st state) == done && $(st msg) == "Nothing can be moved - no receiving disk or size limit fits"* ]]'

echo "== dry run with an over-full disk whose items are all in excluded shares"
make_fixture
echo 'EXCLUDE_SHARES="tv,movies,downloads"' >> "$T/rb.cfg"
bash "$ENGINE" plan; rc=$?
check "excluded-only dry run blames share exclusion" '[[ $rc == 0 && $(st plan_count) == 0 && $(st msg) == "Nothing can be moved - the over-full disk has no items in included shares" ]]'

echo "== dry run with an over-full disk holding only empty folders and items that do not fit"
make_fixture
rm -rf "$T/mnt/disk1/movies" "$T/mnt/disk1/downloads"; mkdir -p "$T/mnt/disk1/tv/Empty Show (2019)"   # tv may not go to disk4, and both shows are too big for disk2 and disk3
bash "$ENGINE" plan; rc=$?
check "empty folders do not hide the nothing-can-be-moved warning" '[[ $rc == 0 && $(st plan_count) == 0 && $(st state) == done && $(st warn) == 1 && $(st msg) == "Nothing can be moved - no receiving disk or size limit fits"* ]]'

echo "== a non-ASCII item name in the move script"
make_fixture
printf -v NAME 'Caf\xc3\xa9 (2019)'   # readable accented name, built from raw UTF-8 bytes
rm -rf "$T/mnt/disk1/movies/Movie One (2020)"
mkdir -p "$T/mnt/disk1/movies/$NAME"
dd if=/dev/urandom of="$T/mnt/disk1/movies/$NAME/data.bin" bs=4k count=100 status=none   # same 400 KiB as the item it replaces
find "$T/mnt/disk1/movies/$NAME" -exec touch -h -d '2 hours ago' {} +
bash "$ENGINE" plan; rc=$?
ACC=$'\xc3\xa9'   # the raw UTF-8 bytes for e-acute
check "readable non-ASCII names appear in the move script" '[[ $rc == 0 ]] && grep "^rsync " "$T/run/moves.sh" 2>/dev/null | grep -qF "$ACC"'
mkdir -p "$T/noloc"   # a box whose locale -a lists no UTF-8 locale (Golem has no C.UTF-8): the engine must not set one
printf '#!/bin/bash\nprintf "C\\nPOSIX\\n"\n' > "$T/noloc/locale"; chmod +x "$T/noloc/locale"
PATH=$T/noloc:$PATH bash "$ENGINE" plan; rc=$?
ESC='\303\251'   # e-acute as printf %q escapes it without a UTF-8 locale
check "without a listed UTF-8 locale, names stay escaped" '[[ $rc == 0 ]] && grep "^rsync " "$T/run/moves.sh" 2>/dev/null | grep -qF "$ESC"'
sed 's/^TOLERANCE_PCT=.*/TOLERANCE_PCT="99"/' "$T/rb.cfg" > "$T/bal.cfg"   # every disk within tolerance: nothing to plan
RB_CFG=$T/bal.cfg bash "$ENGINE" plan; rc=$?
check "a new run clears the previous move script" '[[ $rc == 0 && $(st plan_count) == 0 && ! -e $T/run/moves.sh ]]'

echo "== a newline or tab in a parent folder at item depth 2"
for sep in $'\n' $'\t'; do   # the item that would be planned now sits under a name that splits plan.tsv
  make_fixture
  mv "$T/mnt/disk1/movies/Movie One (2020)" "$T/mnt/disk1/movies/Movie${sep}One"
  echo 'ITEM_DEPTH="2"' >> "$T/rb.cfg"
  bash "$ENGINE" plan; rc=$?
  what=$([[ $sep == $'\n' ]] && echo newline || echo tab)
  check "a parent folder name with a $what is never planned" '[[ $rc == 0 && $(st plan_count) == 0 ]] && ! awk -F"\t" "NF != 5 { bad=1 } END { exit !bad }" "$T/run/plan.tsv"'
done

echo "== pause / resume / stop"
make_fixture extra
mkdir -p "$T/slow"
REAL_RSYNC=$(command -v rsync)
cat > "$T/slow/rsync" <<EOF
#!/bin/bash
# emits rsync --info=progress2 style updates, then does the real copy
printf '%s\n' "\${0##*/}" "\$@" > "$T/slow.argv"
for p in 10 40 70; do printf '      1,234,567  %s%%    2.50MB/s    0:00:03\\r' \$p; sleep 1; done
exec "$REAL_RSYNC" "\$@"
EOF
chmod +x "$T/slow/rsync"
PATH=$T/slow:$PATH setsid bash "$ENGINE" run & sleep 2.5
check "running with a progress feed"         '[[ $(st state) == running && -s $T/run/progress ]]'
check "status.php reports current move"      'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"current\"] and d[\"current\"][\"pct\"]>0"'
echo pause > "$T/run/control"
check "status.php reports the pending pause" 'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"state\"]==\"running\" and d[\"request\"]==\"pause\""'
sleep 5
check "paused after the current move"        '[[ $(st state) == paused && $(st done_count) == 1 ]]'
check "pause start recorded"                 '[[ $(st paused_since) =~ ^[0-9]+$ ]]'
sleep 2
check "status.php counts the ongoing pause"  'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"paused_s\"]>=2"'
echo resume > "$T/run/control"; sleep 4    # > the 3 s pause poll
check "resumed"                              '[[ $(st state) == running ]]'
check "pause time accumulated on resume"     '(( $(st paused_s) >= 2 )) && [[ -z $(st paused_since) ]]'
check "status.php: no pending request after resume" 'php "$STATUS" | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"request\"]==\"\""'
echo stop > "$T/run/control"; n=$(st done_count)     # read after the request: only the move in flight may still finish
check "moves remain after the stop request"  '(( $(st plan_count) - n >= 2 ))'
for _ in $(seq 40); do [[ $(st state) == running ]] || break; sleep 0.5; done
check "stopped after the current move"       '[[ $(st state) == stopped ]] && (( $(st done_count) - n <= 1 ))'

echo "== parity check pause"
make_fixture extra
PATH=$T/slow:$PATH RB_BUSY_POLL_S=1 setsid bash "$ENGINE" run & sleep 2.5
sed -i 's/^mdResyncPos="0"/mdResyncPos="1000"/' "$T/var.ini"   # a parity check starts during the first move
sleep 5
check "parity check pauses before the next move" '[[ $(st state) == paused && $(st pause_reason) == "parity check/rebuild" && $(st paused_since) =~ ^[0-9]+$ ]]'
sed -i 's/^mdResyncPos=.*/mdResyncPos="0"/' "$T/var.ini"; sleep 3    # > the 1 s poll set by RB_BUSY_POLL_S
check "resumes when parity is idle, pause time counted" '[[ $(st state) == running && -z $(st paused_since) ]] && (( $(st paused_s) >= 2 ))'
pid=$(cat "$T/run/pid" 2>/dev/null); [[ -n $pid ]] && kill -TERM -- "-$pid" 2>/dev/null; sleep 1.5

echo "== stop sent just as a pause is resumed"
make_fixture extra
ctl() { echo "$1" > "$T/run/control.tmp" && mv -f "$T/run/control.tmp" "$T/run/control"; }   # atomic, like rebalance-ctl
REAL_CAT=$(command -v cat)
mkdir -p "$T/race"
cat > "$T/race/cat" <<EOF
#!/bin/bash
# the engine reads the control file with cat; the first time it reads "resume", a stop lands straight after the read
"$REAL_CAT" "\$@"; rc=\$?
if [[ \$1 == "$T/run/control" && ! -e "$T/race/fired" && \$("$REAL_CAT" "\$1" 2>/dev/null) == resume ]]; then
  touch "$T/race/fired"; echo stop > "$T/run/control.tmp" && mv -f "$T/run/control.tmp" "$T/run/control"
fi
exit \$rc
EOF
chmod +x "$T/race/cat"
PATH=$T/race:$T/slow:$PATH setsid bash "$ENGINE" run & started
ctl pause
for _ in $(seq 20); do [[ $(st state) == paused ]] && break; sleep 0.5; done
np=$(st done_count); ctl resume
for _ in $(seq 40); do [[ $(st state) == running || $(st state) == paused ]] || break; sleep 0.5; done
check "a stop sent right after resume is kept" '[[ $(st state) == stopped ]] && (( $(st done_count) - np <= 1 ))'
pid=$(cat "$T/run/pid" 2>/dev/null); [[ -n $pid ]] && kill -TERM -- "-$pid" 2>/dev/null; sleep 1.5

echo "== the current move shows its rsync command"
make_fixture extra
rm -f "$T/slow.argv"
PATH=$T/slow:$PATH setsid bash "$ENGINE" run & started
shown=""; want=""; shown_argv=()
for _ in $(seq 40); do   # until rsync runs and the dashboard shows a command; between two moves they can differ for an instant
  shown=$(php "$STATUS" | python3 -c 'import json,sys; c=json.load(sys.stdin)["current"]; print(c.get("cmd", "") if c else "")' 2>/dev/null)
  shown_argv=(); eval "shown_argv=($shown)" 2>/dev/null
  want=$(cat "$T/slow.argv" 2>/dev/null)
  [[ -n $shown && -n $want && $(printf '%s\n' "${shown_argv[@]}") == "$want" ]] && break
  sleep 0.25
done
check "Now moving shows the rsync command that is running" '[[ -n $shown && -n $want && $(printf "%s\n" "${shown_argv[@]}") == "$want" ]]'
pid=$(cat "$T/run/pid" 2>/dev/null); [[ -n $pid ]] && kill -TERM -- "-$pid" 2>/dev/null; sleep 1.5

echo "== abort"
make_fixture extra
PATH=$T/slow:$PATH setsid bash "$ENGINE" run & sleep 2
pid=$(cat "$T/run/pid" 2>/dev/null)
kill -TERM -- "-$pid" 2>/dev/null; sleep 1.5
check "state is aborted"                     '[[ $(st state) == aborted ]]'
check "engine process group is gone"         '[[ -z $(ps -eo pgid=,stat= | awk -v g="$pid" '"'"'$1==g && $2 !~ /Z/'"'"') ]]'    # zombies await reaping by init
check "pid file cleaned up"                  '[[ ! -f $T/run/pid ]]'

echo
if (( FAILS )); then echo "$FAILS check(s) failed"; echo "--- engine log:"; cat "$T/rb.log"; exit 1; fi
echo "all checks passed"
