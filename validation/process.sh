#!/usr/bin/env bash
# Process checks of the kanit binary: what only real child processes, cgroups,
# signals, containers, terminals and the filesystem can show. Decisions and
# text that need no process are unit tests in tests/.
# Usage: validation/process.sh KANIT OUT_DIR [SECTION...]
# OUT_DIR must not exist; every check gets its own working directory there.
# Without a SECTION every section runs. The sections are reuse, cutoff,
# containers, services, failures, termination, admission, inputs, commands,
# monitoring and terminal.
# Container and service checks need rootless Podman with the local images
# named below (kanit never pulls), the terminal checks need tmux and the
# network checks python3; without them those checks are skipped. Run one
# suite at a time: suites share the names of temporary Podman images.
# Exit status: 0 when every check passed, 1 when one failed, 2 for a wrong
# argument or an existing OUT_DIR, 3 when none failed but some were skipped.
set -uo pipefail

all="reuse cutoff containers services failures termination admission inputs commands monitoring terminal"
[ $# -ge 2 ] || { echo "usage: validation/process.sh KANIT OUT_DIR [SECTION...]" >&2; exit 2; }
kanit=$(realpath "$1")
out=$2
shift 2
for name in "$@"; do
  [[ " $all " == *" $name "* ]] || { echo "no section named $name; the sections are: $all" >&2; exit 2; }
done
selected=" ${*:-$all} "
want() { [[ $selected == *" $1 "* ]]; }
[ -e "$out" ] && { echo "output directory exists: $out" >&2; exit 2; }
mkdir -p "$out"
out=$(realpath "$out")
export TZ=UTC LANG=C.UTF-8
pass=0
failed=0
skipped=0

ok() { pass=$((pass + 1)); printf 'pass  %s\n' "$1"; }
bad() { failed=$((failed + 1)); printf 'FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
skip() { skipped=$((skipped + 1)); printf 'skip  %s\n' "$1"; }
wait_until() { local n=$1; for _ in $(seq "$n"); do eval "$2" && return 0; sleep 0.1; done; return 1; }
new() { local d="$out/$1"; mkdir -p "$d"; cd "$d" || exit 2; }
rule() {
  printf '[[rules]]\nname = "%s"\ninput = %s\noutput = %s\nshell = %s\n%s\n[rules.resources]\nthreads = 1\nmemory = "64M"\n\n' \
    "$1" "$2" "$3" "$4" "${5:-}"
}
header() { printf '[workflow]\nname = "%s"\nversion = "1"\n\n' "$1"; }
status_of() { jq -r ".counts.$2" "$1"; }
last_launch() { ls -d .kanit/launches/* | tail -1; }
alive() { [ -d "/proc/$1" ] && ! grep -q '^State:.*Z' "/proc/$1/status" 2>/dev/null; }
iso=(--max-threads 4 --max-memory 2G)

img=community.wave.seqera.io/library/coreutils_grep_gzip_lbzip2_pruned:838ba80435a629f8
star=community.wave.seqera.io/library/htslib_samtools_star_gawk:ae438e9a604351a4
img2=$star
have_images() { command -v podman > /dev/null && podman image exists "$@" 2> /dev/null; }
leftovers() { podman ps --all --quiet --filter "label=kanit.workdir=$PWD" | wc -l; }
drop_alias() {
  local id
  id=$(podman image inspect --format '{{.Id}}' localhost/kanit-check:alias 2> /dev/null) || return 0
  podman untag "$id" localhost/kanit-check:alias
}
crule() { rule "$1" "$2" "$3" "$4" "container = \"${5:-$img}\"
${6:-}"; }
srule() { crule "$1" "$2" "$3" "$4"; printf 'shared = ["%s"]\n\n' "$5"; }
service() { printf '[shared.%s]\ncontainer = "%s"\ncommand = %s\nmemory = "%s"\n\n' "$1" "$img" "$2" "$3"; }
loads() { jq -c 'select(.event == "shared_loading")' "$(last_launch)/events.jsonl" | wc -l; }
no_cgroups() { ! ls -d /sys/fs/cgroup$(jq -r 'select(.event == "launch_started") | .cgroup' "$(last_launch)/events.jsonl" | sed 's|^/sys/fs/cgroup||')/{task,shared}-* 2> /dev/null; }

# --- Reuse ---

if want reuse; then
new nothing-to-run
{ header nothing-to-run; rule a '[]' '["a.txt"]' '"touch a.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" > first.txt 2>&1
"$kanit" run wf.toml "${iso[@]}" > second.txt 2>&1
check "a launch that runs nothing prints no table header above its summary" 'grep -q "^TIME " first.txt && ! grep -q "^TIME " second.txt && grep -q "1 of 1 rule done in .*: 1 reused$" second.txt'

new reuse
echo hello > in.txt
{ header reuse
  rule a '["in.txt"]' '["a.txt"]' '"cat in.txt > a.txt"'
  rule b '["a.txt"]' '["b.txt"]' '"cat a.txt a.txt > b.txt"'
  rule c '["in.txt"]' '["c.txt"]' '"wc -c < in.txt > c.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
check "a second run reuses every rule the first completed" '[ "$(status_of s1.json completed)" = 3 ] && [ "$(status_of s2.json reused)" = 3 ]'
printf 'HELLO\n' > in.txt.new
cp -p in.txt in.txt.ref
cat in.txt.new > in.txt
touch -r in.txt.ref in.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s3.json
check "a same-size rewrite with its mtime restored reruns its consumers" '[ "$(status_of s3.json completed)" = 3 ]'
sed -i 's/cat a.txt a.txt > b.txt/cat a.txt a.txt a.txt > b.txt/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s4.json
check "a command change reruns only that rule" '[ "$(status_of s4.json completed)" = 1 ] && [ "$(status_of s4.json reused)" = 2 ]'
echo tampered > a.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s5.json 2> err5.txt
rc=$?
"$kanit" report -d . > /dev/null 2> refused.err
check "a changed recorded output refuses the launch, whose summary names it and its rule, and report says why it has no attempts" '[ $rc = 1 ] && grep -q "changed since it was recorded" err5.txt && jq -e ".status == \"refused\" and .changed_outputs == [{\"rule\": \"a\", \"path\": \"$PWD/a.txt\"}]" s5.json > /dev/null && grep -q "has no attempts; it was refused: a recorded output changed" refused.err && grep -q "the newest launch that ran attempts is .*: kanit report --launch " refused.err'
"$kanit" run wf.toml "${iso[@]}" -q --rerun -t a --json > s6.json
check "--rerun keeps the earlier bytes in previous/, and the summary counts them" 'grep -rq tampered "$(last_launch)/attempts/a/001/previous/" && jq -e ".previous_bytes == $(cat "$(last_launch)"/attempts/a/001/previous/* | wc -c)" s6.json > /dev/null'
"$kanit" clean wf.toml --previous --dry-run > prev-dry.txt
kept_prev=$(find .kanit -type d -name previous | wc -l)
mkdir -p "$(last_launch)/attempts/a/001/previous/ro/sub" && touch "$(last_launch)/attempts/a/001/previous/ro/sub/f" && chmod 555 "$(last_launch)/attempts/a/001/previous/ro/sub" "$(last_launch)/attempts/a/001/previous/ro"
"$kanit" clean wf.toml --previous > prev.txt
check "clean --previous lists, then removes, every previous/ and nothing else, read-only directories included" 'grep -q "^would remove previous/ of 1 attempt in launch " prev-dry.txt && [ "$kept_prev" -ge 1 ] && [ -z "$(find .kanit -type d -name previous)" ] && grep -qE "previous/ of $kept_prev attempts?[ ,]" prev.txt && [ -f "$(last_launch)/attempts/a/001/record.json" ] && [ -f a.txt ]'
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null
"$kanit" verify wf.toml --content > /dev/null
cp a.txt a.copy && mv a.copy a.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > restored.json
restored_events="$(last_launch)/events.jsonl"
cp a.txt a.copy && echo extra >> a.copy && mv a.copy a.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > changed.json 2> /dev/null
rc=$?
check "an output copied back with its stored bytes is accepted and its consumer reruns; other bytes are refused" 'grep -q sha256 .kanit/state.json && [ "$(status_of restored.json reused)" = 2 ] && [ "$(status_of restored.json completed)" = 1 ] && grep -q output_identity_refreshed "$restored_events" && [ $rc = 1 ] && jq -e ".status == \"refused\"" changed.json > /dev/null'

new rerun-rule
echo x > in.txt
{ header rerun-rule
  rule a '["in.txt"]' '["a.txt"]' '"cat in.txt > a.txt"'
  rule b '["a.txt"]' '["b.txt"]' '"date +%s%N > b.txt"'
  rule c '["b.txt"]' '["c.txt"]' '"cat b.txt > c.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
echo tampered > b.txt
"$kanit" run wf.toml "${iso[@]}" --rerun-rule b -q --json > s2.json
check "--rerun-rule runs the rule and its consumers, keeping a changed output in previous/" '[ "$(status_of s2.json completed)" = 2 ] && [ "$(status_of s2.json reused)" = 1 ] && grep -rq tampered "$(last_launch)/attempts/b/001/previous/"'

new threads-override
{ header threads-override
  rule work_s1 '[]' '["s1.txt"]' '"echo one > s1.txt"'
  rule work_s2 '[]' '["s2.txt"]' '"echo two > s2.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" run wf.toml "${iso[@]}" --threads work=2 -q --json > s2.json
l2=".kanit/launches/$(jq -r .launch s2.json)"
printf '[workflow]\nname = "t"\n[[steps]]\nname = "count"\noutput = ["n.txt"]\nshell = "echo {threads} > n.txt"\nmemory = "1M"\n' > pipeline.toml
"$kanit" prepare -o prepared.toml > /dev/null
"$kanit" run prepared.toml "${iso[@]}" --threads count=3 -q --json > s3.json
check "--threads reruns a step's rules with that thread count, which a prepared {threads} receives" '[ "$(status_of s2.json completed)" = 2 ] && [ "$(jq .request.threads "$l2/attempts/work_s1/001/record.json")" = 2 ] && [ "$(cat n.txt)" = 3 ]'

new undeclared
echo 'sort "$1"' > do.sh && printf 'b\na\n' > in.txt
{ header undeclared; rule a '["in.txt"]' '["out/a.txt"]' '"bash do.sh in.txt > out/a.txt"'; } > wf.toml
"$kanit" validate wf.toml > v.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" plan wf.toml > /dev/null 2> p1.txt
echo 'sort -r "$1"' > do.sh
"$kanit" plan wf.toml > /dev/null 2> p2.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json 2> r2.txt
ev="$(last_launch)/events.jsonl"
note="kanit: note: rule a is reused, but do.sh changed since it ran, and the rule does not declare it; add it to input, or run again with --rerun-rule a"
check "a script a command names without declaring it is noted by validate, and by plan and run once it changed" 'grep -qx "note: the command of rule a names do.sh, which it does not declare, so a change there reruns nothing; add it to input" v.txt && [ ! -s p1.txt ] && grep -qxF "$note" p2.txt && grep -qxF "$note" r2.txt && [ "$(status_of s2.json reused)" = 1 ] && jq -e "select(.event == \"undeclared_changed\") | .rule == \"a\" and .path == \"do.sh\"" "$ev" > /dev/null'
"$kanit" run wf.toml "${iso[@]}" --rerun-rule a -q --json > s3.json
"$kanit" plan wf.toml > /dev/null 2> p3.txt
check "after the rule ran again, its undeclared script counts as it is now" '[ "$(status_of s3.json completed)" = 1 ] && [ ! -s p3.txt ] && [ "$(head -1 out/a.txt)" = b ] && jq -e ".undeclared[0].path == \"do.sh\"" "$(last_launch)/attempts/a/001/record.json" > /dev/null'

new earlier-names
{ header earlier-names; rule a '[]' '["a.txt"]' '"echo ${WORKZ_THREADS} > a.txt"'; } > wf.toml
"$kanit" validate wf.toml > v.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > /dev/null 2> err.txt
check "a command that reads a WORKZ_ variable is noted by validate and by run, with the variable to read" 'grep -qx "note: rule a reads WORKZ_THREADS, which kanit does not set; prepare the workflow again, or write KANIT_THREADS in it and in its template" v.txt && grep -qx "kanit: note: rule a reads WORKZ_THREADS, which kanit does not set; prepare the workflow again, or write KANIT_THREADS in it and in its template" err.txt'

new names
{ header names
  rule host '[]' '["h.txt"]' '"echo x > $KANIT_SCRATCH/t && [ \"$KANIT_SCRATCH\" = \"$KANIT_ATTEMPT_DIR/scratch\" ] && ! env | grep -q ^WORKZ_ && echo $KANIT_RULE $KANIT_THREADS $KANIT_MEMORY_MIB > h.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
given=$(cat h.txt)
"$kanit" clean wf.toml --step host > clean.txt
check "a rule gets its KANIT_ variables and a scratch directory, which clean removes after it completed" '[ "$given" = "host 1 64" ] && [ -d .kanit ] && grep -q "^removed scratch of host attempt 001, " clean.txt && [ ! -e "$(last_launch)/attempts/host/001/scratch" ]'

new workdir
mkdir data && echo hello > data/in.txt
{ header workdir
  rule a '["data/in.txt"]' '["work/a/out.txt"]' '"cat in.txt > out.txt; pwd > where.txt"' 'workdir = "work/a"
links = { "in.txt" = "data/in.txt" }'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
check "a rule runs in its workdir with links to its inputs, which a rerun keeps" '[ "$(cat work/a/out.txt)" = hello ] && [ -L work/a/in.txt ] && [ "$(cat work/a/where.txt)" = "$PWD/work/a" ] && [ "$(status_of s2.json reused)" = 1 ]'
rm work/a/in.txt && echo real > work/a/in.txt
"$kanit" run wf.toml "${iso[@]}" --rerun -q --json > s3.json 2> /dev/null
check "a link never replaces a file that is not a link" '[ "$(status_of s3.json failed)" = 1 ] && [ "$(cat work/a/in.txt)" = real ] && jq -r "select(.event == \"task_failed\") | .reason" "$(last_launch)/events.jsonl" | grep -q "would replace a file"'

new intermediates
{ header intermediates
  rule align '[]' '["a.bam"]' '"seq 1000 > a.bam"' 'intermediate = true'
  rule count '["a.bam"]' '["n.txt"]' '"wc -l < a.bam > n.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" clean wf.toml --intermediates > clean.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
check "clean --intermediates removes a marked output its reader used, and the next launch reuses both rules without it" 'grep -q "^removed a.bam, " clean.txt && [ ! -e a.bam ] && [ "$(status_of s2.json reused)" = 2 ]'
sed -i 's/wc -l < a.bam/wc -c < a.bam/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s3.json
check "a reader that runs again rebuilds the removed output first" '[ "$(status_of s3.json completed)" = 2 ] && [ "$(cat n.txt)" = "$(seq 1000 | wc -c)" ] && "$kanit" verify wf.toml > /dev/null'
"$kanit" clean wf.toml --intermediates > clean2.txt
sed -i 's/wc -c < a.bam > n.txt/&; echo $$ > count.pid; sleep 30/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s4.json 2> /dev/null &
engine=$!
wait_until 100 '[ -s count.pid ] && { [ -s .kanit/state.log ] || ! jq -e ".removed[\"a.bam\"]" .kanit/state.json > /dev/null; }'
kill -KILL $engine
wait $engine 2> /dev/null
check "the rebuilt output's removal mark leaves the saved state before the engine is killed" 'grep -q "^removed a.bam, " clean2.txt && [ -e a.bam ] && ! jq -e ".removed[\"a.bam\"]" .kanit/state.json > /dev/null'

new removed-behind-cutoff
{ header removed-behind-cutoff
  rule list '[]' '["list.txt"]' '"echo same > list.txt"' 'cutoff = true'
  rule sort '["list.txt"]' '["sorted.txt"]' '"sort list.txt > sorted.txt"' 'intermediate = true'
  rule count '["sorted.txt"]' '["count.txt"]' '"wc -l < sorted.txt > count.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
"$kanit" clean wf.toml --intermediates > /dev/null
sed -i 's/echo same/echo  same/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json 2> /dev/null
kept=$(ls sorted.txt 2> /dev/null)
sed -i 's/echo  same/echo   same/; s/wc -l < sorted.txt/wc -c < sorted.txt/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json 2> /dev/null
check "a removed intermediate behind a cutoff rule that repeats stays removed, and is rebuilt once a rule that reads it runs" '[ "$(status_of s1.json reused)" = 2 ] && [ -z "$kept" ] && [ "$(status_of s2.json completed)" = 3 ] && [ "$(cat count.txt)" = 5 ]'

new rebuilt-below-folder
{ header rebuilt-below-folder
  rule trim '[]' '["trim.txt"]' '"echo reads > trim.txt"' 'intermediate = true'
  rule align '["trim.txt"]' '["bam/a.bam"]' '"cat trim.txt > bam/a.bam"'
  rule pack '["bam"]' '["pack.txt"]' '"cat bam/* > pack.txt"'
  rule stats '["trim.txt"]' '["stats.txt"]' '"wc -c < trim.txt > stats.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
"$kanit" clean wf.toml --intermediates > /dev/null
sed -i 's/wc -c/wc -l/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null
check "a rule that reads a folder sees it as it is after a rebuilt rule has written in it" '[ "$(status_of s.json completed)" = 4 ] && [ "$(cat pack.txt stats.txt | xargs)" = "reads 1" ]'

new path-programs
mkdir front side && printf '#!/bin/sh\nexec /usr/bin/cut "$@"\n' > front/cut && printf '#!/bin/sh\n' > side/paste && chmod +x front/cut side/paste
echo abc > in.txt
{ header path-programs
  rule first '["in.txt"]' '["first.txt"]' '"cut -c1 in.txt > first.txt"'
  rule count '["in.txt"]' '["count.txt"]' '"wc -l < in.txt > count.txt"'
  rule join '["first.txt", "count.txt"]' '["join.txt"]' '"cat first.txt count.txt > join.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
PATH="$PWD/none:$PATH:$PATH" "$kanit" run wf.toml "${iso[@]}" -q --json > s1.json 2> err1.txt
PATH="$PWD/side:$PATH" "$kanit" run wf.toml "${iso[@]}" -q --json > s2.json 2> err2.txt
check "another text of PATH that finds the same programs runs nothing again, and one that no command names is noted" '[ "$(status_of s1.json reused)" = 3 ] && [ ! -s err1.txt ] && [ "$(status_of s2.json reused)" = 3 ] && grep -qF "paste is $PWD/side/paste, was " err2.txt && jq -e "select(.event == \"programs_moved\") | .name == \"paste\"" "$(last_launch)/events.jsonl" > /dev/null'
PATH="$PWD/front:$PATH" "$kanit" plan wf.toml --rules > plan.txt 2> note.txt
PATH="$PWD/front:$PATH" "$kanit" explain wf.toml first > explain.txt
PATH="$PWD/front:$PATH" "$kanit" run wf.toml "${iso[@]}" -q --json > s3.json 2> /dev/null
PATH="$PWD/front:$PATH" "$kanit" run wf.toml "${iso[@]}" -q --json > s4.json 2> /dev/null
"$kanit" plan wf.toml --rules > back.txt
check "a program found in another folder runs the rules that name it, and plan and explain name the program" '[ ! -s note.txt ] && grep -qE "^first +run +PATH finds another cut$" plan.txt && grep -qE "^count +reuse " plan.txt && grep -qF "cut is $PWD/front/cut, was " explain.txt && [ "$(status_of s3.json completed)" = 2 ] && [ "$(status_of s4.json reused)" = 3 ] && grep -qE "^first +run +PATH finds another cut$" back.txt'
mkdir scripts && cd scripts && mkdir tools && echo 'cut -c1 "$1"' > tools/first.sh && printf '#!/usr/bin/env bash\nwc -l "$1"\n' > tools/count && chmod +x tools/count && cp ../in.txt .
{ header path-scripts
  rule first '["in.txt"]' '["first.txt"]' '"bash tools/first.sh in.txt > first.txt"'
  rule count '["in.txt"]' '["count.txt"]' '"tools/count in.txt > count.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
PATH="$PWD/../front:$PATH" "$kanit" plan wf.toml --rules > plan.txt 2> note.txt
PATH="$PWD/../front:$PATH" "$kanit" explain wf.toml first > explain.txt
check "a program that only a script of the command names runs its rule, and plan and explain name the script" '[ ! -s note.txt ] && grep -qE "^first +run +PATH finds another cut, named in tools/first.sh$" plan.txt && grep -qE "^count +reuse " plan.txt && grep -qE "cut is .*/front/cut, was .*, named in tools/first.sh$" explain.txt'
cd .. && mkdir next && cp wf.toml in.txt next/ && cd next
PATH="$PWD/../side:$PATH" "$kanit" run wf.toml --from .. "${iso[@]}" -q --json > s.json 2> /dev/null
check "--from takes results made under another PATH that finds the same programs for them" '[ "$(jq -c "[.taken, .counts.completed]" s.json)" = "[1,2]" ]'

new copied
mkdir run tar new && cd run && mkdir raw && echo one > raw/1 && echo in > in.txt && echo 'cat "$@"' > join.sh
{ header copied
  rule a '["in.txt"]' '["a.txt"]' '"cat in.txt > a.txt"'
  rule b '["a.txt", "raw"]' '["b.txt"]' '"bash ./join.sh a.txt raw/1 > b.txt"'
  rule c '["b.txt", "/etc/hostname"]' '["c.txt"]' '"cat b.txt > c.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
cd .. && cp -a run cp && tar -C run --format=ustar -cf - . | tar -C tar -xf -
cd cp
"$kanit" plan wf.toml --rules > plan.txt 2> plan.err
"$kanit" run wf.toml "${iso[@]}" -q --json > refused.json 2> /dev/null
chmod -R a-w . 2> /dev/null
cp wf.toml join.sh ../new/ && cp -p in.txt ../new/ && cp -rp raw ../new/ && chmod -R u+w ../new && cd ../new
"$kanit" plan wf.toml --rules --from ../cp > plan.txt 2> plan.err
"$kanit" run wf.toml "${iso[@]}" -q --json --from ../cp --copied > s.json 2> /dev/null
chmod -R u+w ../cp && cd ../cp
"$kanit" verify wf.toml --copied > verify.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
check "a copied folder is refused with the way out named, and once taken reuses every result without a note" '[ "$(jq -r .status refused.json)" = refused ] && jq -r .error refused.json | grep -q "look like copies, .* kanit verify --copied lets its results be reused" && grep -q "kanit: note: 4 files look like copies of recorded ones" plan.err && grep -q "^5 files are taken for the recorded ones, by size and modification time; 1 folder too" verify.txt && [ "$(status_of s.json reused)" = 3 ] && [ ! -s err.txt ]'
check "--from takes the results of a copied folder that cannot be written to only with --copied" 'grep -q "if that folder was copied, --copied lets its results be taken" ../new/plan.err && ! grep -qE "^a +take " ../new/plan.txt && [ "$(jq .taken ../new/s.json)" -ge 1 ] && [ "$(cat ../new/c.txt | xargs)" = "in one" ]'
cd ../tar
"$kanit" verify wf.toml --copied --content > verify.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "an archive that keeps whole seconds can be taken too" '[ "$(status_of s.json reused)" = 3 ] && grep -q "3 digests stored: all match" verify.txt'
cd .. && cp -a tar edited && cd edited && touch -r b.txt ref && printf 'IN\none\n' > b.txt && touch -r ref b.txt && echo more >> raw/2
"$kanit" verify wf.toml --copied > verify.txt
vrc=$?
"$kanit" plan wf.toml --rules > plan.txt 2> /dev/null
check "a copy whose bytes differ from a stored digest is named and its readers run, though size and time agree" '[ $vrc = 1 ] && grep -qE "^changed +b +b.txt$" verify.txt && grep -qE "^a +reuse " plan.txt && grep -qE "^c +run " plan.txt'

new from
mkdir v1 v2 && cd v1 && mkdir tools && echo "S1 S2" > sheet.csv && echo 'sort "$1"' > tools/norm.sh
{ header from
  rule align '["sheet.csv"]' '["bam/a.bam"]' '"cat sheet.csv > bam/a.bam; echo index > bam/a.bam.bai; mkdir -p bam/work; echo part > bam/work/part"' 'log = "logs/align.log"'
  rule norm '["bam/a.bam"]' '["norm.txt"]' '"bash tools/norm.sh bam/a.bam > norm.txt"' 'cutoff = true'
  rule trim '["sheet.csv"]' '["trim.txt"]' '"cat sheet.csv > trim.txt"' 'intermediate = true'
  rule files '["bam", "trim.txt"]' '["files.txt"]' '"find bam -type f | LC_ALL=C sort > files.txt"'
  rule call '["bam/a.bam", "norm.txt"]' '["out/calls.txt"]' '"cat bam/a.bam.bai norm.txt > out/calls.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
"$kanit" clean wf.toml --intermediates > /dev/null
cp -r sheet.csv tools wf.toml ../v2/ && cd ../v2 && sed -i 's/norm.txt > out/norm.txt norm.txt > out/' wf.toml
listed() { (cd ../v1 && find . -printf '%p %i %s %T@ %C@\n' | LC_ALL=C sort | sha256sum); }
before=$(listed)
"$kanit" plan wf.toml --from ../v1 --json > plan.json
"$kanit" run wf.toml --from ../v1 "${iso[@]}" -q --json > s.json
after=$(listed)
check "a new folder takes the results another folder has, runs only what differs as plan says, and leaves that folder as it was" '[ "$(jq -c "[.take, .run]" plan.json)" = "[4,1]" ] && [ "$(jq -c "[.taken, .counts.reused, .counts.completed]" s.json)" = "[4,4,1]" ] && [ "$(xargs < out/calls.txt)" = "index S1 S2 S1 S2" ] && [ "$before" = "$after" ]'
check "undeclared files beside a taken output come along, and a removed intermediate counts as removed" '[ "$(cat bam/a.bam.bai bam/work/part | xargs)" = "index part" ] && cmp -s logs/align.log ../v1/logs/align.log && [ ! -e trim.txt ] && "$kanit" verify wf.toml | grep -q "all match; 1 intermediate removed"'
cd .. && mv v1 gone && cd v2
"$kanit" run wf.toml "${iso[@]}" -q --json > again.json
"$kanit" explain wf.toml norm > explain.txt
"$kanit" logs align > logs.txt 2>&1
"$kanit" report --methods > methods.txt
"$kanit" clean wf.toml --keep 0 > clean.txt
check "taken results stand on their own once the other folder is gone: reuse, explain, logs, methods and clean --keep" '[ "$(status_of again.json reused)" = 5 ] && grep -q "^  taken from: .*/from/v1$" explain.txt && ! grep -q "changed since" explain.txt && grep -q "attempt 1  completed" logs.txt && [ "$(sed -n "/^launches$/,/^$/p" methods.txt | grep -c " rule")" = 2 ] && grep -q "holds recorded attempts" clean.txt && "$kanit" logs align > /dev/null'
cd .. && mv gone v1 && mkdir v3 v4 && cp -r v1/sheet.csv v1/tools v1/wf.toml v3/ && cp -r v1/sheet.csv v1/tools v1/wf.toml v4/ && cd v3
echo 'sort -r "$1"' > tools/norm.sh && mkdir bam && cp -p ../v1/bam/a.bam bam/
"$kanit" plan wf.toml --from ../v1 --rules > plan.txt
check "plan --from names a script that differs here, and takes up the copies a killed launch left" 'grep -qE "^norm +run +tools/norm.sh, which its command names, differs here$" plan.txt && grep -qE "^call +run +producer norm runs; reused if its outputs repeat$" plan.txt && grep -qE "^align +take +unchanged$" plan.txt && grep -q "^2 to run, 3 to take from .*/from/v1, 0 to reuse$" plan.txt'
"$kanit" run wf.toml --from ../v1 "${iso[@]}" -q --json > s.json 2> /dev/null
check "a result behind a cutoff rule that runs comes along, and is reused once that rule writes the same bytes" '[ "$(jq -c "[.taken, .counts.reused, .counts.completed]" s.json)" = "[4,4,1]" ] && [ "$(xargs < out/calls.txt)" = "index S1 S2" ] && "$kanit" verify wf.toml | grep -q "all match"'
mkdir ../v5 ../v6 && cp -r ../v1/sheet.csv ../v1/tools ../v1/wf.toml ../v5/ && cp -r ../v1/sheet.csv ../v1/tools ../v1/wf.toml ../v6/ && cd ../v5
"$kanit" run wf.toml --from ../v1 -t align "${iso[@]}" -q > /dev/null 2>&1
"$kanit" run wf.toml --from ../v1 "${iso[@]}" -q > /dev/null 2>&1
cd ../v6
"$kanit" run wf.toml --from ../v5 "${iso[@]}" -q --json > s.json 2> /dev/null
"$kanit" explain wf.toml call > explain.txt
check "results are taken on from a folder that took them itself in two launches, and still name the folder that made them" '[ "$(jq -c "[.taken, .counts.completed]" s.json)" = "[5,0]" ] && grep -q "^  taken from: .*/from/v1$" explain.txt && "$kanit" verify wf.toml > /dev/null'
cd ../v4
"$kanit" run wf.toml --from . "${iso[@]}" -q > /dev/null 2> own.txt
rc1=$?
"$kanit" run wf.toml --from ../v1/tools "${iso[@]}" -q > /dev/null 2> none.txt
rc2=$?
exec 8< ../v1/.kanit/lock && flock -x 8
"$kanit" run wf.toml --from ../v1 "${iso[@]}" -q > /dev/null 2> busy.txt
rc3=$?
exec 8<&-
check "--from refuses the working directory itself, a folder without records and one where a launch runs" '[ "$rc1 $rc2 $rc3" = "2 2 2" ] && grep -q "names the working directory itself" own.txt && grep -q "v1/tools holds no kanit records" none.txt && grep -q "a launch is running in .*/v1; take its results once it has ended" busy.txt && [ ! -e bam ]'
fi

# --- Early cutoff ---

if want cutoff; then
new cutoff
echo data > in.txt
{ header cutoff
  rule up '["in.txt"]' '["up.txt"]' '"tr a-z A-Z < in.txt > up.txt"' 'cutoff = true'
  rule down '["up.txt"]' '["down.txt"]' '"cat up.txt up.txt > down.txt"'
  rule plain '["in.txt"]' '["plain.txt"]' '"tr a-z A-Z < in.txt > plain.txt"'
  rule after '["plain.txt"]' '["after.txt"]' '"cat plain.txt plain.txt > after.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > c1.json
digest_len=$(jq -r ".outputs[0].sha256 | length" "$(last_launch)/attempts/up/001/record.json")
rm up.txt plain.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > c2.json
down_reused=$(jq -c 'select(.event == "task_reused") | select(.rule == "down")' "$(last_launch)/events.jsonl" | wc -l)
echo other > in.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > c3.json
check "a cutoff rule records its output digests; the same bytes keep its consumer reused, other bytes rerun it" '[ "$(status_of c1.json completed)" = 4 ] && [ "$digest_len" = 64 ] && [ "$(status_of c2.json completed)" = 3 ] && [ "$down_reused" = 1 ] && [ "$(status_of c3.json completed)" = 4 ]'
fi

# --- Containers ---

if want containers; then
if have_images "$img"; then
trap drop_alias EXIT

new container-scratch
{ header container-scratch; crule c '[]' '["c.txt"]' '"echo x > $KANIT_SCRATCH/t && cat $KANIT_SCRATCH/t > c.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "a container rule writes its scratch directory" '[ "$(cat c.txt)" = x ] && [ -f "$(last_launch)/attempts/c/001/scratch/t" ]'

new container
mkdir out && echo hello > in.txt
{ header container
  crule up '["in.txt"]' '["out/up.txt"]' '"tr a-z A-Z < in.txt > out/up.txt; echo to-stdout; head -c 60000000 /dev/zero | gzip -1 > /dev/null; if touch rogue.txt 2>/dev/null; then echo writable; else echo read-only; fi; if (exec 3<>/dev/tcp/1.1.1.1/53) 2>/dev/null; then echo net; else echo no-net; fi"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
a="$(last_launch)/attempts/up/001"
check "a container rule writes its output, owned by the user, and logs its stdout" '[ "$(cat out/up.txt)" = HELLO ] && [ "$(stat -c %u out/up.txt)" = "$(id -u)" ] && head -1 "$a/stdout.log" | grep -q to-stdout'
check "a container sees a read-only working directory and no network" 'grep -q read-only "$a/stdout.log" && grep -q no-net "$a/stdout.log" && [ ! -e rogue.txt ]'
check "the attempt counters cover the container, not only the podman client" 'jq -e ".cpu_source == \"cgroup\" and .cpu_s > .rusage.cpu_s and .cpu_s > 0.1" "$a/record.json" > /dev/null'
podman image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$img" | sed '/^$/d; s/^/    digest   /' > digests.txt
"$kanit" report --methods > methods.txt
check "the methods text names the registry digests of a container rule's image under its name" '[ -s digests.txt ] && [ "$(grep "^    digest " methods.txt)" = "$(cat digests.txt)" ] && grep -A1 -F "    image    $img" methods.txt | grep -q "^    digest "'
check "a finished container is removed" '[ "$(leftovers)" = 0 ]'
podman tag "$img" localhost/kanit-check:alias
{ header container; crule up '["in.txt"]' '["out/up.txt"]' '"tr a-z A-Z < in.txt > out/up.txt; echo to-stdout; head -c 60000000 /dev/zero | gzip -1 > /dev/null; if touch rogue.txt 2>/dev/null; then echo writable; else echo read-only; fi; if (exec 3<>/dev/tcp/1.1.1.1/53) 2>/dev/null; then echo net; else echo no-net; fi"' localhost/kanit-check:alias; } > alias.toml
"$kanit" run alias.toml "${iso[@]}" -q --json > s3.json
drop_alias
check "a retagged image with the same ID keeps its rule reused" '[ "$(status_of s3.json reused)" = 1 ]'
if have_images "$img2"; then
podman tag "$img2" localhost/kanit-check:alias
"$kanit" plan alias.toml --rules > plan.txt
check "a tag that now names another image reruns its rule" 'grep -qE "^up +run +command changed$" plan.txt'
drop_alias
else skip "a tag naming another image (needs the image $img2)"; fi
"$kanit" run alias.toml "${iso[@]}" -q --json > s4.json 2> err4.txt
rc=$?
check "a missing image refuses the launch without pulling" '[ $rc = 2 ] && jq -e ".status == \"refused\" and (.error | test(\"not available locally\"))" s4.json > /dev/null'

new container-records
{ header container-records; crule w '[]' '["top.txt"]' '"if touch .kanit/planted 2> /dev/null; then echo wrote; else echo denied; fi > top.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "a container rule writing at the top of the working directory cannot write the records" '[ "$(cat top.txt)" = denied ] && [ ! -e .kanit/planted ]'

new container-secret
{ header container-secret; crule s '[]' '["s.txt"]' '"sleep 2; printf %s \"$PASSED_SECRET\" > s.txt"'; } > wf.toml
PASSED_SECRET=passed-secret-value "$kanit" run wf.toml "${iso[@]}" --pass-env PASSED_SECRET -q --json > s.json &
runner=$!
bash -c 'sleep 3; :' passed-secret-value &
decoy=$!
wait_until 40 'grep -qa "passed-secre[t]-value" "/proc/$decoy/cmdline" 2> /dev/null'
control=0
found=$(grep -la "passed-secre[t]-value" /proc/[0-9]*/cmdline 2> /dev/null)
[[ $found == *"/proc/$decoy/"* ]] && control=1
kill $decoy
wait $decoy 2> /dev/null
seen=0
for _ in $(seq 25); do [ -n "$(grep -la "passed-secre[t]-value" /proc/[0-9]*/cmdline 2> /dev/null)" ] && seen=1; sleep 0.1; done
wait $runner
check "a passed variable reaches a container rule without its value in Podman's arguments" '[ $control = 1 ] && [ "$(status_of s.json completed)" = 1 ] && [ "$(cat s.txt)" = passed-secret-value ] && [ $seen = 0 ]'

new container-workdir
echo inside > in.txt
{ header container-workdir; crule c '["in.txt"]' '["work/c/o.txt"]' '"tr a-z A-Z < in.txt > o.txt"' "" 'workdir = "work/c"
links = { "in.txt" = "in.txt" }'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "a container rule runs in its workdir with its links" '[ "$(cat work/c/o.txt)" = INSIDE ] && [ "$(leftovers)" = 0 ]'

new container-sizing
{ header container-sizing; crule big '[]' '["b.txt"]' '"x=$(head -c 200000000 /dev/zero | tr \"\\\\0\" a); touch b.txt"'; } > wf.toml
sed -i 's/memory = "64M"/memory = "1G"/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
"$kanit" report -d . --suggest --format json > suggest.json
check "a container rule is sized by its cgroup peak, not by the client's RSS" 'jq -e ".[0].step == \"big\" and .[0].used_basis == \"cgroup\" and .[0].used_mib > 300 and .[0].suggest_mib >= .[0].used_mib" suggest.json > /dev/null'

new container-mounts
echo "kanit-check release" > os-release
{ header container-mounts; crule m '[]' '["m.txt"]' '"cat /etc/os-release > m.txt"' "" 'mounts = { "os-release" = "/etc/os-release" }'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
check "a mount places a host file over a path in the image" '[ "$(cat m.txt)" = "kanit-check release" ]'

new container-path
{ header container-path; crule inside '[]' '["a.txt"]' '"echo $PATH > a.txt"'; } > wf.toml
"$kanit" run wf.toml -q > /dev/null 2>&1
mkdir front && printf '#!/bin/sh\n' > front/echo && chmod +x front/echo
PATH="$PWD/front:$PATH" "$kanit" run wf.toml -q --json > s.json 2> err.txt
check "a container rule gets the PATH of its image, and another one outside runs it not again" '[ "$(status_of s.json reused)" = 1 ] && [ ! -s err.txt ] && ! grep -q "$PWD" a.txt'

new container-failures
{ header container-failures
  crule hog '[]' '["h.txt"]' '"x=$(head -c 400000000 /dev/zero | tr \"\\\\0\" a); touch h.txt"'
  crule slow '[]' '["s.txt"]' '"sleep 30; touch s.txt"' "" 'timeout = "1s"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k --grace 2 -q --json > s.json 2> err.txt
check "a container above its memory request is killed as out of memory" 'grep -qE "FAIL +(\S+ +)?hog .*  out of memory$" err.txt && jq -e ".cgroup.oom_kill >= 1" "$(last_launch)/attempts/hog/001/record.json" > /dev/null'
check "a timed-out container is stopped" 'grep -qE "FAIL +(\S+ +)?slow .*  timed out after 1.0 s$" err.txt'
check "failed containers leave no container and no cgroup behind" '[ "$(leftovers)" = 0 ] && ! ls -d /sys/fs/cgroup$(jq -r "select(.event == \"launch_started\") | .cgroup" "$(last_launch)/events.jsonl" | sed "s|^/sys/fs/cgroup||")/task-* 2> /dev/null'

new container-interrupt
{ header container-interrupt; crule long '[]' '["l.txt"]' '"sleep 60; touch l.txt"'; } > wf.toml
setsid "$kanit" run wf.toml "${iso[@]}" --grace 1 -q --json > s.json 2> err.txt &
launcher=$!
wait_until 100 '[ "$(leftovers)" = 1 ]'
kill -INT -- -$launcher
wait $launcher
rc=$?
check "an interrupt stops a running container and removes it" '[ $rc = 130 ] && [ "$(status_of s.json cancelled)" = 1 ] && [ "$(leftovers)" = 0 ]'

new container-crash
{ header container-crash; crule long '[]' '["l.txt"]' '"sleep 60; touch l.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json 2>/dev/null &
engine=$!
wait_until 100 '[ "$(leftovers)" = 1 ]'
kill -KILL $engine
wait $engine 2>/dev/null
{ header container-crash; crule long '[]' '["l.txt"]' '"touch l.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
check "a container left by a killed engine is removed by the next launch" 'jq -e "select(.event == \"containers_checked\") | select(.leftovers_removed >= 1)" "$(last_launch)/events.jsonl" > /dev/null && [ "$(leftovers)" = 0 ] && [ "$(status_of s2.json completed)" = 1 ]'
{ header container-crash; crule long '[]' '["l.txt"]' '"sleep 60; touch l.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" --rerun -q --json > s3.json 2>/dev/null &
engine=$!
wait_until 100 '[ "$(leftovers)" = 1 ]'
kill -KILL $engine
wait $engine 2>/dev/null
"$kanit" clean -d . > clean.txt
check "clean removes a container left by a killed engine" 'grep -q "removed 1 container and " clean.txt && [ "$(leftovers)" = 0 ]'

new container-version
{ header container-version
  crule c1 '[]' '["c1.txt"]' '"touch c1.txt"' "$img" 'version = "sort --version | head -1"'
  crule c2 '[]' '["c2.txt"]' '"touch c2.txt"' "$img" 'version = "sort --version | head -1"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
l=".kanit/launches/$(jq -r .launch s.json)"
check "a version command runs once per image in the image, and the record names the image ID" 'jq -e ".v == 1 and (.commands | length) == 1 and (.commands[0].output | startswith(\"sort (GNU coreutils)\")) and .commands[0].image == \"$(jq -r .image "$l/attempts/c1/001/record.json")\"" "$l/versions.json" > /dev/null'
check "the record lists the image's registry digests beside its ID, as podman lists them" '[ "$(jq -c .image_digests "$l/attempts/c1/001/record.json")" = "$(podman image inspect --format "{{json .RepoDigests}}" "$img")" ] && jq -e ".image_digests | length > 0" "$l/attempts/c1/001/record.json" > /dev/null'

new container-version-reuse
{ header container-version-reuse; crule c1 '[]' '["c1.txt"]' '"touch c1.txt"' "$img" 'version = "date +%s%N"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
v1=".kanit/launches/$(jq -r .launch s1.json)/versions.json"
v2=".kanit/launches/$(jq -r .launch s2.json)/versions.json"
check "a launch takes a container version an earlier launch recorded for the same image ID and command, without starting the container" '[ "$(jq -r ".commands[0].status" "$v2")" = completed ] && [ "$(jq -r ".commands[0].output" "$v1")" = "$(jq -r ".commands[0].output" "$v2")" ] && [ -n "$(jq -r ".commands[0].output" "$v1")" ]'

new 'container:12,30'
{ header container-colon; crule c '[]' '["c.txt"]' '"pwd > c.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "a container rule runs in a working directory with a colon and a comma in its path" '[ "$(cat c.txt)" = "$PWD" ]'

new container-shared-built
{ header container-shared-built
  printf '[shared.ix]\npath = "ix.bin"\n\n'
  rule index '[]' '["ix.bin"]' '"head -c 20M /dev/urandom > ix.bin"'
  srule c1 '[]' '["c1.txt"]' '"cksum < ix.bin > c1.txt"' ix
  srule c2 '[]' '["c2.txt"]' '"cksum < ix.bin > c2.txt"' ix
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "container rules read an index that a host rule of the same launch wrote, loaded once" '[ "$(status_of s.json completed)" = 3 ] && [ "$(loads)" = 1 ] && [ "$(cat c1.txt)" = "$(cksum < ix.bin)" ] && cmp -s c1.txt c2.txt'
else skip "container rules (needs rootless Podman with $img)"; fi
fi

# --- Shared services ---

if want services; then
if have_images "$img"; then
new service
{ header service
  service seg '"ipcmk -M 67108864; echo loaded"' 128M
  srule u1 '[]' '["u1.txt"]' '"ipcs -m > u1.txt"' seg
  srule u2 '[]' '["u2.txt"]' '"ipcs -m > u2.txt"' seg
  srule u3 '["u1.txt", "u2.txt"]' '["u3.txt"]' '"ipcs -m > u3.txt"' seg
} > wf.toml
"$kanit" run wf.toml --max-threads 4 --max-memory 360M -q --json > s1.json
log=$(ls "$(last_launch)"/shared/seg-1.stderr.log)
check "rules joining a service see the System V segment it created" '[ "$(status_of s1.json completed)" = 3 ] && grep -q " 67108864 " u1.txt && grep -q " 67108864 " u2.txt && grep -q " 67108864 " u3.txt'
check "a service is loaded once for its users and counts its memory once, so two users fit beside it" '[ "$(loads)" = 1 ] && ! grep -q "\"reason\":\"memory\"" "$(last_launch)/events.jsonl"'
check "the service command's output goes to its log, not the readiness line" 'grep -q "Shared memory id" "$log" && grep -q loaded "$log"'
check "a released service leaves no container and no cgroup behind" '[ "$(leftovers)" = 0 ] && no_cgroups'
"$kanit" run wf.toml --max-threads 4 --max-memory 360M -q --json > s2.json
check "rules joining a service are reused without starting it" '[ "$(status_of s2.json reused)" = 3 ] && [ "$(loads)" = 0 ]'

if have_images "$star"; then
new service-star
awk 'BEGIN { srand(7); printf ">chr1\n"; for (i = 0; i < 2000000; i++) { g = g substr("ACGT", int(rand() * 4) + 1, 1); if (i % 80 == 79) { print g; s = s g; g = "" } }
  for (r = 0; r < 2; r++) { f = "r" r ".fq"; for (k = 0; k < 20000; k++) { p = int(rand() * (length(s) - 100)) + 1; printf "@r%d\n%s\n+\n%s\n", k, substr(s, p, 100), sprintf("%100s", "") > f } } }' > genome.fa
sed -i '/^+$/{n;s/ /I/g}' r0.fq r1.fq
star_rule() {
  printf '[[rules]]\nname = "%s"\ninput = ["genome/SA", "r%s.fq"]\noutput = ["%s/%s/Aligned.out.sam"]\ncontainer = "%s"\nshell = "STAR --genomeDir genome --genomeLoad %s --readFilesIn r%s.fq --outFileNamePrefix %s/%s/ --outSAMtype SAM"\n[rules.resources]\nmemory = "400M"\n%s\n' \
    "$1" "$2" "$4" "$2" "$star" "$3" "$2" "$4" "$2" "${5:-}"
}
{ header service-star
  printf '[shared.genome]\npath = "genome"\ncontainer = "%s"\ncommand = "STAR --genomeDir %s/genome --genomeLoad LoadAndExit --outFileNamePrefix /tmp/"\nmemory = "200M"\n\n' "$star" "$PWD"
  printf '[[rules]]\nname = "index"\ninput = ["genome.fa"]\noutput = ["genome/SA"]\ncontainer = "%s"\nshell = "STAR --runMode genomeGenerate --genomeDir genome --genomeFastaFiles genome.fa --genomeSAindexNbases 9 --outFileNamePrefix genome/"\n[rules.resources]\nmemory = "1G"\n\n' "$star"
  star_rule shared0 0 LoadAndKeep shared 'shared = ["genome"]'
  star_rule shared1 1 LoadAndKeep shared 'shared = ["genome"]'
  star_rule own0 0 NoSharedMemory own
  star_rule own1 1 NoSharedMemory own
} > wf.toml
mkdir -p genome shared/0 shared/1 own/0 own/1
timeout 120 "$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "STAR aligns against a genome its service loaded once, with the same alignments" '[ "$(status_of s.json completed)" = 5 ] && [ "$(loads)" = 1 ] && grep -q "Found genome in shared memory" shared/0/Log.out && cmp -s <(grep -v "^@" shared/0/Aligned.out.sam) <(grep -v "^@" own/0/Aligned.out.sam) && cmp -s <(grep -v "^@" shared/1/Aligned.out.sam) <(grep -v "^@" own/1/Aligned.out.sam)'
svc_peak=$(jq -r 'select(.event == "shared_released") | .memory_peak' "$(last_launch)/events.jsonl")
check "the genome is charged to the service's cgroup" '[ "$svc_peak" -ge "$(stat -c %s genome/SA)" ] && [ "$(leftovers)" = 0 ]'
else skip "STAR with a shared genome service (needs the image $star)"; fi

new service-gap
{ header service-gap
  service seg '"ipcmk -M 1048576"' 128M
  srule u1 '[]' '["u1.txt"]' '"touch u1.txt"' seg
  rule big '["u1.txt"]' '["big.txt"]' '"touch big.txt"'
  srule u2 '["big.txt"]' '["u2.txt"]' '"touch u2.txt"' seg
} > wf.toml
sed -i '/name = "big"/,/memory/ s/memory = "64M"/memory = "128M"/' wf.toml
timeout 60 "$kanit" run wf.toml --max-threads 4 --max-memory 270M -q --json > s.json
check "an idle service gives its memory to a rule that needs it, and starts again later" '[ "$(status_of s.json completed)" = 3 ] && [ "$(loads)" = 2 ] && [ "$(leftovers)" = 0 ]'

new service-index
{ header service-index
  rule build '[]' '["idx/data"]' '"echo v1 > idx/data"'
  printf '[shared.ix]\npath = "idx"\ncontainer = "%s"\ncommand = "cat %s/idx/data > /dev/null"\nmemory = "64M"\n\n' "$img" "$PWD"
  srule use '[]' '["u.txt"]' '"cat idx/data > u.txt"' ix
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
sed -i 's/echo v1/echo v2/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
ev="$(last_launch)/events.jsonl"
check "a rebuilt service index runs the rules that join it again, after the rule that writes it" '[ "$(status_of s1.json completed)" = 2 ] && [ "$(status_of s2.json completed)" = 2 ] && [ "$(cat u.txt)" = v2 ]'
check "records name the shared input each attempt held and the attempts each holder served" 'jq -e "select(.event == \"task_started\" and .rule == \"use\") | .shared == [\"ix\"]" "$ev" > /dev/null && jq -e "select(.event == \"shared_released\") | .users == 1 and .held_s > 0" "$ev" > /dev/null'

new service-lost
{ header service-lost
  service seg '"ipcmk -M 1048576"' 64M
  srule u1 '[]' '["u1.txt"]' '"touch u1.txt"' seg
  rule gap '["u1.txt"]' '["gap.txt"]' '"touch gap-started; sleep 3; touch gap.txt"'
  srule u2 '["gap.txt"]' '["u2.txt"]' '"ipcs -m | grep -q 1048576 && touch u2.txt"' seg
} > wf.toml
timeout 60 "$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt &
wait_until 200 '[ -e gap-started ]'
podman kill "$(podman ps --quiet --filter "label=kanit.workdir=$PWD" --filter name=-shared-seg-)" > /dev/null
wait $!
check "a service that dies while no rule uses it loads again for the next rule" '[ "$(status_of s.json completed)" = 3 ] && [ "$(loads)" = 2 ] && [ "$(leftovers)" = 0 ]'

new service-retry
{ header service-retry
  service seg '"ipcmk -M 1048576"' 64M
  srule flaky '[]' '["r.txt"]' '"if [ -f tried ]; then touch r.txt; else touch tried; exit 1; fi"' seg
} > wf.toml
sed -i 's/^name = "flaky"/&\nretries = 1/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "a retried rule keeps its service instead of loading it again" '[ "$(status_of s.json completed)" = 1 ] && [ -f tried ] && [ "$(loads)" = 1 ]'

new service-failures
{ header service-failures
  service broken '"echo cannot load >&2; exit 3"' 64M
  service fat '"x=$(head -c 200000000 /dev/zero | tr \"\\\\0\" a)"' 32M
  srule b1 '[]' '["b1.txt"]' '"touch b1.txt"' broken
  rule p '[]' '["p.txt"]' '"sleep 0.5; touch p.txt"'
  srule b2 '["p.txt"]' '["b2.txt"]' '"touch b2.txt"' broken
  srule f1 '[]' '["f1.txt"]' '"touch f1.txt"' fat
} > wf.toml
timeout 60 "$kanit" run wf.toml "${iso[@]}" -k -q --json > s.json 2> err.txt
rc=$?
reason() { jq -r "select(.event == \"task_failed\") | select(.rule == \"$1\") | .reason" "$(last_launch)/events.jsonl"; }
check "a service that fails before it is ready fails its rules, also one admitted later, with the service's last line" '[ $rc = 1 ] && [ "$(reason b1)" = "shared input broken could not be loaded: exited with status 3 before it was ready: cannot load" ] && [ "$(reason b2)" = "$(reason b1)" ] && [ "$(status_of s.json completed)" = 1 ] && grep -qE "FAIL +(\S+ +)?b1 .*shared input broken could not be loaded" err.txt && grep -qE "FAIL +(\S+ +)?b2 .*shared input broken could not be loaded" err.txt'
check "a service above its memory is reported as out of memory, and failed services leave nothing behind" 'reason f1 | grep -q "^shared input fat could not be loaded: out of memory" && [ "$(leftovers)" = 0 ] && no_cgroups'

new service-dies
{ header service-dies
  service seg '"ipcmk -M 1048576"' 64M
  srule u '[]' '["u.txt"]' '"touch started.txt; sleep 20; touch u.txt"' seg
} > wf.toml
mkdir -p once && printf '#!/bin/sh\ncase "$1 $*" in rm*shared-seg*) [ -e "%s/refused" ] || { touch "%s/refused"; exit 125; } ;; esac\nexec %s "$@"\n' "$PWD" "$PWD" "$(command -v podman)" > once/podman && chmod +x once/podman
PATH="$PWD/once:$PATH" timeout 60 "$kanit" run wf.toml "${iso[@]}" --grace 1 -q --json > s.json 2> /dev/null &
launcher=$!
wait_until 100 '[ -f started.txt ]'
podman kill "$(podman ps --quiet --filter "label=kanit.workdir=$PWD" --filter name=-shared-seg-)" > /dev/null
wait $launcher
rc=$?
check "the container of a service that died is gone after the launch, also when Podman refuses to remove it at first" '[ -e refused ] && [ "$(leftovers)" = 0 ]'
check "a service that dies after it was ready fails the rule running against it" '[ $rc = 1 ] && [ "$(status_of s.json failed)" = 1 ] && [ "$(status_of s.json completed)" = 0 ] && [ ! -e u.txt ] && jq -r ".failures[0].reason" s.json | grep -q "^shared service seg failed while the rule used it: " && [ "$(jq -r ".rules | length" .kanit/state.json)" = 0 ]'

new service-timeout
{ header service-timeout
  service slow '"sleep 30"' 64M | sed 's/^memory = "64M"$/&\ntimeout = "1s"/'
  srule u '[]' '["u.txt"]' '"touch u.txt"' slow
} > wf.toml
timeout 60 "$kanit" run wf.toml "${iso[@]}" --grace 1 -q --json > s.json
check "a service that is not ready within its timeout fails its users and is removed" '[ "$(jq -r "select(.event == \"task_failed\") | .reason" "$(last_launch)/events.jsonl")" = "shared input slow could not be loaded: did not become ready within 1 s" ] && [ "$(leftovers)" = 0 ]'

new service-retry-start
echo mounted-ok > flag.txt
{ header service-retry-start
  service seg '"case $KANIT_SERVICE_STOP in *-1.stop) echo first start fails >&2; exit 3 ;; esac; cat /etc/kanit-flag >&2; ipcmk -M 1048576"' 64M | sed 's/^memory = "64M"$/&\nretries = 1\nmounts = { "flag.txt" = "\/etc\/kanit-flag" }/'
  srule u '[]' '["u.txt"]' '"ipcs -m > u.txt"' seg
} > wf.toml
timeout 60 "$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null
check "a service that fails before it is ready starts again within its retries, with its mounts" '[ "$(status_of s.json completed)" = 1 ] && [ "$(loads)" = 2 ] && jq -e "select(.event == \"shared_retry\")" "$(last_launch)/events.jsonl" > /dev/null && grep -q " 1048576 " u.txt && grep -q mounted-ok "$(last_launch)/shared/seg-2.stderr.log"'

new service-interrupt
{ header service-interrupt
  service slow '"sleep 60"' 64M
  srule u '[]' '["u.txt"]' '"touch u.txt"' slow
} > wf.toml
setsid "$kanit" run wf.toml "${iso[@]}" --grace 1 -q --json > s.json 2> err.txt &
launcher=$!
wait_until 100 '[ "$(leftovers)" = 1 ]'
kill -INT -- -$launcher
wait $launcher
rc=$?
check "an interrupt stops a loading service and removes it" '[ $rc = 130 ] && [ "$(status_of s.json cancelled)" = 1 ] && [ "$(leftovers)" = 0 ]'

new service-crash
{ header service-crash
  service seg '"true"' 64M
  srule u '[]' '["u.txt"]' '"sleep 60; touch u.txt"' seg
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json 2> /dev/null &
engine=$!
wait_until 100 '[ "$(leftovers)" = 2 ]'
kill -KILL $engine
wait $engine 2> /dev/null
run_cg=$(jq -r 'select(.event == "launch_started") | .cgroup' "$(last_launch)/events.jsonl")
wait_until 50 '[ ! -d "$run_cg" ]'
check "a killed engine's service and container rules end with it" '[ ! -d "$run_cg" ]'
"$kanit" clean -d . > clean.txt
check "clean removes the containers a killed engine left recorded" '[ "$(leftovers)" = 0 ] && grep -q "removed 2 containers and " clean.txt'
else skip "shared services (needs rootless Podman with $img)"; fi
fi

# --- Failures ---

if want failures; then
new failure
{ header failure
  rule bad '[]' '["bad.txt"]' '"echo boom >&2; exit 3"'
  rule child '["bad.txt"]' '["child.txt"]' '"cat bad.txt > child.txt"'
  rule slow '[]' '["slow.txt"]' '"sleep 1; echo ok > slow.txt"' 'priority = -1'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --max-threads 1 -q --json > s1.json 2> err1.txt
rc=$?
check "a failure stops the run with status 1, names the exit status under the column header even with -q, and keeps stderr" '[ $rc = 1 ] && [ "$(status_of s1.json failed)" = 1 ] && [ "$(status_of s1.json blocked)" = 1 ] && head -1 err1.txt | grep -q "^TIME  " && grep -qE "FAIL +bad .*  exit 3$" err1.txt && grep -q boom "$(last_launch)/attempts/bad/001/stderr.log"'
check "the summary lists each failed and blocked rule with its reason" 'jq -e "[.failures[] | [.rule, .status, .reason]] == [[\"bad\", \"failed\", \"exited with status 3: boom\"], [\"child\", \"blocked\", \"it needs a rule that did not complete\"]] and (.failures[0].stderr | endswith(\"/attempts/bad/001/stderr.log\"))" s1.json > /dev/null'
"$kanit" run wf.toml "${iso[@]}" -k --json > s2.json 2> err2.txt
check "--keep-going completes independent rules, whose rows carry no note of the failure" '[ "$(status_of s2.json completed)" = 1 ] && [ -f slow.txt ] && grep -q "BLOCK .*after bad failed" err2.txt && grep -q "DONE .*slow" err2.txt && ! grep "DONE .*slow" err2.txt | grep -q after'

new retry-on
{ header retry-on
  rule once '[]' '["once.txt"]' '"case $KANIT_ATTEMPT_DIR in */001) exit 3 ;; esac; echo ok > once.txt"' 'retries = 1'
  rule memory-only '[]' '["m.txt"]' '"exit 3"' $'retries = 2\nretry_on = ["memory"]'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k -q --json > s.json 2> err.txt
check "retries cover every failure by default, and only the failures retry_on names when it is set" '[ "$(status_of s.json completed)" = 1 ] && [ -f once.txt ] && [ "$(ls -d "$(last_launch)"/attempts/once/* | wc -l)" = 2 ] && [ "$(ls -d "$(last_launch)"/attempts/memory-only/* | wc -l)" = 1 ]'

new memory-retry
{ header memory-retry
  rule grows '[]' '["grown.txt"]' '"dd if=/dev/zero of=/dev/null bs=80M count=1 2> /dev/null && echo $KANIT_MEMORY_MIB > grown.txt"' 'retries = 1'
  rule capped '[]' '["capped.txt"]' '"dd if=/dev/zero of=/dev/null bs=80M count=1 2> /dev/null && echo ok > capped.txt"' $'retries = 2\nmemory_max = "64M"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k -q --json > s.json 2> err.txt
g="$(last_launch)/attempts/grows"
check "an attempt killed for memory runs again with twice the memory, and not past memory_max" '[ "$(status_of s.json completed)" = 1 ] && [ "$(cat grown.txt)" = 128 ] && [ "$(jq .memory_mib "$g/002/request.json")" = 128 ] && [ "$(ls -d "$(last_launch)"/attempts/capped/* | wc -l)" = 1 ] && jq -e "select(.event == \"task_retry\" and .rule == \"grows\") | .memory_mib == 128" "$(last_launch)/events.jsonl" > /dev/null'

new outputs
{ header outputs
  rule quiet '[]' '["never.txt"]' '"true"'
  rule link '[]' '["s.txt"]' '"ln -s wf.toml s.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k -q --json > s.json 2> err.txt
check "exit 0 without a declared output, or with one written as a symlink, fails the attempt" 'grep -qE "FAIL +quiet .*  exited 0 without output never.txt$" err.txt && jq -r ".failures[].reason" s.json | grep -q "^exited 0, but its output s.txt is not a regular file$"'

new diagnostics
echo not-for-the-records > ../diagnostics-secret
{ header diagnostics
  rule align '[]' '["a/s1.bam"]' '"mkdir -p a/s1; printf \"loaded\\nFATAL ERROR: genome too large\\n\" > a/s1/Log.out; ln -sf ../../../diagnostics-secret a/s1/leak.log; exit 4"' 'diagnostics = ["a/s1/Log.out", "a/s1/absent.log", "a/s1/leak.log"]'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
"$kanit" logs align > logs.txt
d="$(last_launch)/attempts/align/001"
check "a failed rule keeps the tail of its diagnostics, quoted when stderr is empty, and logs shows them" 'grep -qE "FAIL +\S+ .*  exit 4$" err.txt && grep -qE "^ +[|│] FATAL ERROR: genome too large" err.txt && [ "$(jq -c .diagnostics "$d/record.json")" = "[\"a/s1/Log.out\"]" ] && grep -q loaded "$d/diagnostics/a/s1/Log.out" && jq -e ".failures[0].diagnostics == [\"$PWD/$d/diagnostics/a/s1/Log.out\"]" s.json > /dev/null && grep -qE "^diagnostics a/s1/Log.out  align  attempt 1  failed, exit 4  " logs.txt'
check "diagnostics never copy a file from outside the working directory" '! grep -rq not-for-the-records "$d"'

new versions
{ printf '[workflow]\nname = "versions"\nversion = "2.1"\n\n'
  rule up_s1 '[]' '["s1.txt"]' '"echo one > s1.txt"' $'step = "up"\ntool = "upper"\nversion = "echo upper 1.4.2"'
  rule up_s2 '[]' '["s2.txt"]' '"echo two > s2.txt"' $'step = "up"\ntool = "upper"\nversion = "echo upper 1.4.2"'
  rule join '["s1.txt", "s2.txt"]' '["all.txt"]' '"cat s1.txt s2.txt > all.txt"'
  rule t '[]' '["t.txt"]' '"touch t.txt"' $'tool = "t"\nversion = "no_such_tool_xyz --version"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
"$kanit" run wf.toml "${iso[@]}" --rerun-rule join --json > s2.json 2> err2.txt
v1=".kanit/launches/$(jq -r .launch s1.json)/versions.json"
check "a version command runs once per launch before the first rule, also for reused rules, a failing one records no version, and the header names each step's tool and version" '[ "$(jq -c "[.commands[] | select(.status != \"failed\") | .output]" "$v1")" = "[\"upper 1.4.2\"]" ] && jq -e "[.commands[] | select(.status == \"failed\") | .exit_code] == [127]" "$v1" > /dev/null && cmp -s "$v1" "$(last_launch)/versions.json" && grep -qE "^ +upper +1\.4\.2 +up +2$" err2.txt && grep -qE "^ +t +failed +t +1$" err2.txt && ! grep -qE "^[0-9:]{8} .* tool " err2.txt'

new versions-slow
{ header versions-slow; rule v '[]' '["v.txt"]' '"touch v.txt"' $'tool = "slowtool"\nversion = "sleep 7; echo slowtool 3.1"'; } > wf.toml
"$kanit" run wf.toml --no-isolation > out.txt 2> err.txt
check "a version command slower than the start wait shows measuring in the header, runs beside the rules, and the summary names its version" 'grep -qE "^ +slowtool +measuring +v +1$" err.txt && grep -qE "^ +tools +slowtool 3\.1$" out.txt && jq -e "[.commands[].status] == [\"completed\"]" "$(last_launch)/versions.json" > /dev/null'

new prepare
mkdir reads && echo one > reads/a.txt && echo two > reads/b.txt
printf 'sample\treads\nA\treads/a.txt\nB\treads/b.txt\n' > samples.tsv
cat > pipeline.toml <<'TOML'
[workflow]
name = "prepared"
[defaults]
memory = "64M"
[samples]
sheet = "samples.tsv"
[[steps]]
name = "upper"
for_each = "sample"
input = ["{reads}"]
output = ["up/{sample}.txt"]
shell = "awk '{print toupper($0)}' {input} > {output}"
[[steps]]
name = "join"
input = ["up/{sample}.txt"]
output = ["all.txt"]
shell = "cat {input} > {output}"
TOML
"$kanit" prepare > prep.txt
"$kanit" prepare --check > check1.txt
crc1=$?
"$kanit" run "${iso[@]}" -q --json > s.json
check "prepare writes a workflow that runs, and --check finds it unchanged" 'grep -q "^wrote .*/workflow.toml: 3 rules from 2 steps" prep.txt && [ "$(status_of s.json completed)" = 3 ] && [ "$(cat all.txt)" = "$(printf "ONE\nTWO")" ] && [ $crc1 = 0 ]'
cp workflow.toml before.toml
printf '[[steps]]\nname = "again"\noutput = ["all.txt"]\nshell = "true"\n' >> pipeline.toml
"$kanit" prepare --check 2> badc.txt
bcrc=$?
[ -e workflow.toml.prepare-tmp ] && kept_c=1 || kept_c=0
"$kanit" prepare 2> bad.txt
brc=$?
mkdir valid valid/own-tmp
printf '[workflow]\nname = "p"\n[[steps]]\nname = "a"\noutput = ["a.txt"]\nshell = "touch a.txt"\nmemory = "1M"\n' > valid/pipeline.toml
(cd valid && TMPDIR=$PWD/own-tmp "$kanit" prepare --check > chk.out 2>&1)
check "a template that does not validate leaves the workflow alone and keeps its draft to read; --check leaves no file behind" '[ $brc = 2 ] && cmp -s before.toml workflow.toml && [ -e workflow.toml.prepare-tmp ] && [ $bcrc = 2 ] && [ $kept_c = 0 ] && grep -q "prepare would write 1 rule from 1 step" valid/chk.out && [ -z "$(ls valid/own-tmp)" ]'

new setup-failure
{ header setup-failure
  rule logged '[]' '["l.txt"]' '"touch l.txt"' 'log = "logs/l.log"'
  rule moved '[]' '["ro/m.txt"]' '"touch ro/m.txt"'
  rule other '[]' '["o.txt"]' '"sleep 0.5; touch o.txt"'
} > wf.toml
touch logs
mkdir ro && touch ro/m.txt && chmod 555 ro
"$kanit" run wf.toml "${iso[@]}" -k -q --json > s.json 2> err.txt
chmod 755 ro
check "a log that cannot be written or an output that cannot be moved aside fails its rule, which keeps its record, and the launch goes on" '[ "$(jq -r .reason "$(last_launch)/attempts/logged/001/record.json")" = "cannot write its log or benchmark file: a part of the path is not a directory" ] && grep -qE "FAIL +moved +cannot move its earlier output ro/m.txt into previous/: permission denied, or a read-only file system" err.txt && [ "$(status_of s.json failed)" = 2 ] && [ "$(status_of s.json completed)" = 1 ] && jq -e ".error == null" s.json > /dev/null'

new failed-rerun
{ header failed-rerun; rule r '[]' '["out.txt"]' '"echo A > out.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
sed -i 's|"echo A > out.txt"|"echo partial > out.txt; exit 3"|' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json 2> /dev/null
"$kanit" verify wf.toml > /dev/null
vrc=$?
check "a failed rerun puts the last result back with its record, and keeps what it wrote in failed/" '[ "$(status_of s2.json failed)" = 1 ] && [ "$(cat out.txt)" = A ] && [ $vrc = 0 ] && [ "$(cat "$(last_launch)/attempts/r/001/failed/0-out.txt")" = partial ] && jq -e "select(.event == \"output_restored\")" "$(last_launch)/events.jsonl" > /dev/null'

new failed-rerun-readers
{ header failed-rerun-readers; rule a '[]' '["dir/a.txt"]' '"[ ! -e bad ] || exit 3; echo good > dir/a.txt"'; rule b '["dir/a.txt"]' '["b.txt"]' '"cp dir/a.txt b.txt"'; rule c '["dir"]' '["c.txt"]' '"cat dir/* > c.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
touch bad
"$kanit" run wf.toml "${iso[@]}" --rerun-rule a -q --json > s2.json 2> /dev/null
"$kanit" run wf.toml "${iso[@]}" -q --json > s3.json
check "rules that read an output put back after a failed rerun, by itself or in a directory, are reused with it" '[ "$(status_of s2.json failed)" = 1 ] && [ "$(status_of s3.json reused)" = 3 ]'
echo tampered > dir/a.txt
"$kanit" run wf.toml "${iso[@]}" --rerun-rule a -q --json > s4.json 2> /dev/null
"$kanit" verify wf.toml > v.txt
vrc=$?
"$kanit" run wf.toml "${iso[@]}" -q --json > s5.json 2> /dev/null
rc=$?
check "an output changed by hand is still refused after a failed rerun put it back" '[ "$(status_of s4.json failed)" = 1 ] && [ "$(cat dir/a.txt)" = tampered ] && [ $vrc = 1 ] && grep -q "^changed " v.txt && [ $rc = 1 ] && [ "$(cat b.txt)" = good ]'

new left-rule
{ header left-rule; rule a '[]' '["a.txt"]' '"echo A > a.txt"'; rule b '["a.txt"]' '["b.txt"]' '"cat a.txt > b.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
sed -i 's/echo A > a.txt/echo B > a.txt; exit 1/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null 2>&1
{ header left-rule; rule b '["a.txt"]' '["b.txt"]' '"cat a.txt > b.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s3.json 2> /dev/null
"$kanit" run wf.toml "${iso[@]}" -q --json > s4.json 2> /dev/null
check "a file put back after a failed rerun is a plain input once its rule has left the workflow" '[ "$(cat a.txt b.txt | xargs)" = "A A" ] && [ "$(status_of s3.json completed)" = 1 ] && [ "$(status_of s4.json reused)" = 1 ]'

new failed-rerun-folder
{ header failed-rerun-folder; rule a '[]' '["out/a.txt", "other/b.txt"]' '"if [ -e bad ]; then rm -r out; [ ! -e worse ] || touch out; exit 3; fi; echo A > out/a.txt; echo B > other/b.txt"'; rule r '["out/a.txt", "other/b.txt"]' '["r.txt"]' '"cat out/a.txt other/b.txt > r.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
touch bad
"$kanit" run wf.toml "${iso[@]}" --rerun-rule a -q --json > s2.json 2> err2.txt
"$kanit" run wf.toml "${iso[@]}" -q --json > s3.json
check "a rule that deletes its output folder and then fails gets every earlier output back" '[ "$(status_of s2.json failed)" = 1 ] && ! grep -q WARN err2.txt && [ "$(cat out/a.txt other/b.txt | xargs)" = "A B" ] && [ "$(status_of s3.json reused)" = 2 ]'
touch worse
"$kanit" run wf.toml "${iso[@]}" --rerun-rule a -q --json > s4.json 2> err4.txt
check "an output that cannot be put back is named with where it is, and the others come back" 'grep -q "WARN .*cannot put its earlier outputs back from .*/attempts/a/001/previous: " err4.txt && [ "$(cat other/b.txt)" = B ] && [ "$(cat "$(last_launch)/attempts/a/001/previous/0-a.txt")" = A ]'

new failed-fresh
echo s > src.txt
{ header failed-fresh; rule make '["src.txt"]' '["o.txt"]' '"if [ -f fail ]; then echo partial > o.txt; exit 1; fi; cat src.txt > o.txt"'; } > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s1.json
rm o.txt && touch fail
"$kanit" run wf.toml --no-isolation -q --json > s2.json 2> /dev/null
check "a failed attempt's partial output with no earlier copy goes to failed/" '[ ! -e o.txt ] && [ "$(cat "$(last_launch)/attempts/make/001/failed/0-o.txt")" = partial ] && jq -e "select(.event == \"output_failed\")" "$(last_launch)/events.jsonl" > /dev/null'

new mutate-input
echo 1 > in.txt
{ header mutate-input; rule r '["in.txt"]' '["out.txt"]' '"cat in.txt > out.txt; echo 2 >> in.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null
rc=$?
check "a rule whose input changed while it ran counts as failed, with the reason" '[ $rc = 1 ] && [ "$(status_of s.json completed)" = 0 ] && [ "$(status_of s.json failed)" = 1 ] && [ "$(jq -r ".failures[0].reason" s.json)" = "its inputs changed while the launch ran; run it again" ]'

new start-record
echo x > in.txt && mkdir work && echo file > work/i
{ header start-record; rule w '["in.txt"]' '["work/o.txt"]' '"true"' 'workdir = "work"
links = { "i" = "in.txt" }'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null
timeout 10 "$kanit" logs w --follow > f.txt
frc=$?
check "an attempt that cannot start ends with its record, and logs --follow returns" 'r="$(last_launch)/attempts/w/001/record.json"; [ "$(jq -r .status "$r")" = failed ] && [ "$(jq -r .started "$r")" = null ] && [ $frc = 0 ]'
sed -i 's/^workdir = "work"$/&\nretries = 2/' wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json 2> /dev/null
check "an attempt that cannot start uses all the rule's retries, and each attempt keeps its record" 'l="$(last_launch)/attempts/w"; [ "$(status_of s2.json failed)" = 1 ] && [ "$(jq -r .error s2.json)" = null ] && [ "$(jq -r .status "$l/001/record.json" "$l/002/record.json" "$l/003/record.json" 2> /dev/null | tr "\n" " ")" = "failed failed failed " ] && jq -e "select(.event == \"task_retry\")" "$(last_launch)/events.jsonl" > /dev/null'
echo ref > ref.txt
printf '[workflow]\nname = "start-record"\nversion = "1"\n\n[shared.ref]\npath = "ref.txt"\n\n[[rules]]\nname = "w"\ninput = ["in.txt"]\noutput = ["work/o.txt"]\nshell = "true"\nworkdir = "work"\nlinks = { "i" = "in.txt" }\nretries = 1\n[rules.resources]\nmemory = "64M"\nshared = ["ref"]\n' > shared.toml
"$kanit" run shared.toml "${iso[@]}" -q --json > s3.json 2> /dev/null
check "a retry after a failed start keeps its shared input loaded" '[ "$(status_of s3.json failed)" = 1 ] && [ "$(grep -c "\"shared_loaded\"" "$(last_launch)/events.jsonl")" = 1 ] && [ -f "$(last_launch)/attempts/w/002/record.json" ]'

new retry
{ header retry
  rule fail_once '[]' '["out.txt"]' '"echo partial > out.txt; if test ! -f attempted; then touch attempted; echo intentional >&2; exit 23; fi; echo recovered > out.txt"'
  rule child '["out.txt"]' '["child.txt"]' '"cat out.txt > child.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --retry 1 -q --json > s.json 2> err.txt
check "a retry keeps both attempts, and the first keeps its partial output in failed/" '[ "$(status_of s.json completed)" = 2 ] && [ -f "$(last_launch)/attempts/fail_once/002/record.json" ] && grep -rq partial "$(last_launch)/attempts/fail_once/001/failed/" && [ "$(cat child.txt)" = recovered ]'

new failed-branch
echo fail > flag
{ header failed-branch
  rule fail '["flag"]' '["out.txt"]' '"test \"$(cat flag)\" = pass; echo good > out.txt"'
  rule child '["out.txt"]' '["child.txt"]' '"cat out.txt > child.txt"'
  rule independent '[]' '["other.txt"]' '"echo good > other.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k -q --json > s1.json 2> /dev/null
echo pass > flag
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json
check "after a fixed failure, independent work is reused and the branch runs" '[ "$(status_of s1.json blocked)" = 1 ] && [ "$(status_of s2.json reused)" = 1 ] && [ "$(status_of s2.json completed)" = 2 ]'

new logs-wait
write_logs() { { header logs-wait; rule a '[]' '["a.txt"]' "\"$1; echo a > a.txt\""; rule b '["a.txt"]' '["b.txt"]' "\"echo $2 >&2; touch b.txt\""; } > wf.toml; }
write_logs "true" first-b
"$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
write_logs "sleep 2" second-b
"$kanit" run wf.toml "${iso[@]}" -q --json > s2.json &
engine=$!
wait_until 100 '[ "$(ls .kanit/launches | wc -l)" = 2 ]'
timeout 30 "$kanit" logs b --follow > f.txt 2> f.err
frc=$?
wait $engine
check "logs --follow waits for the running launch to start the rule and follows that attempt" '[ $frc = 0 ] && grep -q second-b f.txt && ! grep -q first-b f.txt'

new logs-size
{ header logs-size
  rule verbose '[]' '["out.txt"]' '"printf START; head -c 200000 /dev/zero | tr \"\\\\0\" x; echo END; head -c 200000 /dev/zero | tr \"\\\\0\" y >&2; echo good > out.txt"' 'log = "logs/verbose.log"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
a="$(last_launch)/attempts/verbose/001"
check "complete separate logs and the combined log are retained" 'head -c 5 "$a/stdout.log" | grep -q START && [ $(stat -c %s "$a/stdout.log") -gt 200000 ] && [ $(stat -c %s "$a/stderr.log") -ge 200000 ] && [ $(stat -c %s logs/verbose.log) -gt 400000 ]'
fi

# --- Termination ---

if want termination; then
new hangup
{ header hangup; rule a '[]' '["a.txt"]' '"touch started; sleep 2; touch a.txt"'; } > wf.toml
for way in "" --no-isolation; do
  nohup "$kanit" run wf.toml "${iso[@]}" $way --rerun -q --json > "nohup$way.json" 2> /dev/null &
  wait_until 100 '[ -e started ]' && rm started
  kill -HUP $!
  wait $!
  "$kanit" run wf.toml "${iso[@]}" $way --rerun -q --json > "plain$way.json" 2> /dev/null &
  wait_until 100 '[ -e started ]' && rm started
  kill -HUP $!
  wait $!
done
check "a hangup stops a launch, isolated or not, unless nohup started it" '[ "$(cat nohup*.json | jq -r .status | sort | uniq -c | xargs)" = "2 completed" ] && [ "$(cat plain*.json | jq -r .status | sort | uniq -c | xargs)" = "2 interrupted" ]'

new timeout
{ header timeout
  rule sleeper '[]' '["s.txt"]' '"sleep 30; touch s.txt"' 'timeout = "1s"'
  rule stubborn '[]' '["t.txt"]' '"trap \"\" TERM; while true; do sleep 0.2; done"' 'timeout = "1s"'
} > wf.toml
start=$(date +%s)
"$kanit" run wf.toml "${iso[@]}" -k --grace 2 -q --json > s.json 2> err.txt
took=$(( $(date +%s) - start ))
check "timeouts end both tasks, one ignoring SIGTERM, after the grace period ($took s)" '[ "$(status_of s.json failed)" = 2 ] && [ $took -le 20 ] && grep -qE "FAIL +\S+ .*  timed out after 1.0 s$" err.txt'
{ header timeout; rule quick '[]' '["q.txt"]' '"touch q.txt"' 'timeout = "18446744073709551615"'; } > far.toml
"$kanit" run far.toml "${iso[@]}" --grace 18446744073709551615 -q --json > f.json 2> f.err
check "the largest timeout and grace end a launch with its summary" '[ "$(status_of f.json completed)" = 1 ] && [ ! -s f.err ]'

new grace-children
printf '%s\n' "trap 'sleep 1; echo tidied > \"\$1\"; exit 0' TERM" 'while :; do sleep 0.1; done' > tool.sh
{ header grace-children; rule tidy '[]' '["t.txt"]' '"bash tool.sh tidied.txt; touch t.txt"' 'timeout = "1s"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" --grace 5 -q --json > s.json 2> err.txt
{ header grace-children; rule tidy '[]' '["t.txt"]' '"bash tool.sh bare.txt; touch t.txt"' 'timeout = "1s"'; } > bare.toml
"$kanit" run bare.toml --no-isolation --grace 5 -q --json > b.json 2> /dev/null
check "a stopped rule's tool gets the grace period after its shell exits, with and without isolation" '[ "$(status_of s.json failed)" = 1 ] && grep -qE "FAIL +\S+ .*  timed out after 1.0 s$" err.txt && [ "$(cat tidied.txt 2>/dev/null)" = tidied ] && [ "$(status_of b.json failed)" = 1 ] && [ "$(cat bare.txt 2>/dev/null)" = tidied ]'

new escaped
{ header escaped
  rule leaver '[]' '["l.txt"]' '"setsid sleep 300 < /dev/null > /dev/null 2>&1 & echo $! > ../escaped.pid; echo ok > l.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
pid=$(cat ../escaped.pid)
wait_until 50 '[ -z "$pid" ] || ! alive "$pid"'
check "a process that leaves the task's session is ended with its cgroup" '[ -n "$pid" ] && ! alive $pid'

new oom
{ header oom; rule hog '[]' '["h.txt"]' '"dd if=/dev/zero of=/dev/null bs=300M count=1 2> /dev/null; touch h.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
check "a task above its memory request is OOM-killed as a whole, shell included, and reported" 'grep -qE "FAIL +hog .* / +64 MiB .*  out of memory$" err.txt && jq -e ".cgroup.oom_kill >= 1 and .signal == 9 and .exit_code == null" "$(last_launch)/attempts/hog/001/record.json" > /dev/null'
{ header oom; rule swap '[]' '["s.txt"]' '"cg=$(sed -n \"s/^0:://p\" /proc/self/cgroup); cat /sys/fs/cgroup${cg%/*}/memory.swap.max > s.txt"'; } > swap.toml
"$kanit" run swap.toml "${iso[@]}" -q --json > swap.json
check "the run's scope allows tasks no swap" '[ "$(cat s.txt)" = 0 ]'

new interrupt
{ header interrupt
  rule long1 '[]' '["l1.txt"]' '"sleep 60; touch l1.txt"'
  rule long2 '[]' '["l2.txt"]' '"trap \"\" TERM INT; while true; do sleep 0.2; done"'
} > wf.toml
setsid "$kanit" run wf.toml "${iso[@]}" --grace 1 --json > s.json 2> err.txt &
launcher=$!
wait_until 100 '[ "$(grep -hs task_started .kanit/launches/*/events.jsonl | wc -l)" -ge 2 ]'
kill -INT -- -$launcher
wait $launcher
rc=$?
check "an interrupt cancels running tasks, exits 130 and leaves no task process" '[ $rc = 130 ] && [ "$(status_of s.json cancelled)" = 2 ] && ! pgrep -s $launcher > /dev/null'

new terminate
{ header terminate; rule slow '[]' '["done.txt"]' '"sleep 8 & echo $! > child.pid; echo started > started.txt; wait; echo late > done.txt"'; } > wf.toml
"$kanit" run wf.toml --max-threads 2 --max-memory 256M -q --json > s.json 2> err.txt &
launcher=$!
wait_until 100 '[ -f started.txt ]'
kill -TERM $launcher
wait $launcher
rc=$?
child=$(cat child.pid)
wait_until 50 '[ -z "$child" ] || ! alive "$child"'
{ header terminate; rule slow '[]' '["done.txt"]' '"echo resumed > done.txt"'; } > wf.toml
"$kanit" run wf.toml --max-threads 2 --max-memory 256M -q --json > s2.json
check "SIGTERM to the launcher stops the run and its children, and a later run completes the rule" '[ $rc = 130 ] && [ -n "$child" ] && ! alive $child && [ "$(cat done.txt)" = resumed ]'

new crash
{ header crash
  rule first '[]' '["1.txt"]' '"echo 1 > 1.txt"'
  rule second '["1.txt"]' '["2.txt"]' '"echo $$ > ../crash-task.pid; sleep 30; echo 2 > 2.txt"'
} > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s1.json &
engine=$!
wait_until 100 'jq -e .rules.first .kanit/state.json > /dev/null 2>&1'
"$kanit" plan wf.toml > live.txt 2> live.err
"$kanit" report -d . > live-report.tsv 2> live-report.err
kill -KILL $engine
wait $engine 2>/dev/null
wait_until 20 '[ ! -d /proc/"$(cat ../crash-task.pid)" ]'
check "without isolation, a task ends with a killed engine" '[ -s ../crash-task.pid ] && [ ! -d /proc/"$(cat ../crash-task.pid)" ]'
"$kanit" status -d . --json > st.json 2> st.err
src=$?
sleep 1.1
"$kanit" status -d . --json > st2.json 2> /dev/null
check "status of a launch whose engine was killed keeps its elapsed time at the last event" '[ "$(jq .elapsed_s st.json)" = "$(jq .elapsed_s st2.json)" ]'
"$kanit" control -d . cancel > ctl.txt 2> ctl.err
crc=$?
timeout 10 "$kanit" watch -d . --interval 200 > w.txt 2> w.err
wrc=$?
check "status, control and watch see that a killed engine's launch did not finish; plan and report saw it running" '[ $src = 1 ] && [ "$(jq -r .status st.json)" = unfinished ] && grep -q "did not finish" st.err && [ $crc = 1 ] && grep -q "no engine runs it" ctl.err && [ $wrc = 1 ] && grep -q "did not finish" w.err && grep -q "a launch is running in" live.err && grep -q "is still running; its attempts that have not ended have no record yet" live-report.err'
"$kanit" plan wf.toml --rules > plan.txt 2> plan.err
check "after a killed engine, finished rules are reused and the interrupted one runs again" 'grep -qE "^first +reuse " plan.txt && grep -qE "^second +run " plan.txt && ! grep -q "a launch is running" plan.err'

new crash-isolated
{ header crash-isolated; rule long '[]' '["l.txt"]' '"echo $$ > pid.txt; sleep 30; touch l.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null &
engine=$!
wait_until 50 '[ -s pid.txt ]'
kill -KILL $engine
wait $engine 2> /dev/null
wait_until 20 '[ ! -d /proc/"$(cat pid.txt)" ]'
check "an isolated task ends with a killed engine" '[ -s pid.txt ] && [ ! -d /proc/"$(cat pid.txt)" ]'

new crash-previous
{ header crash-previous; rule r '[]' '["out.txt"]' '"echo A > out.txt"'; } > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s1.json
sed -i 's|"echo A > out.txt"|"sleep 30; echo B > out.txt"|' wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s2.json 2> /dev/null &
engine=$!
wait_until 50 '[ ! -e out.txt ]'
kill -KILL $engine
wait $engine 2> /dev/null
moved=$([ -e out.txt ] && echo no || echo yes)
"$kanit" clean -d . --keep 0 > ck.txt
"$kanit" clean -d . --previous > cp.txt
copy=$(cat "$(last_launch)/attempts/r/001/previous/0-out.txt" 2> /dev/null)
check "clean keeps the only copy of an output a killed launch moved aside" '[ $moved = yes ] && [ "$copy" = A ] && grep -q "hold outputs a killed launch moved aside" ck.txt && grep -q "it holds outputs the next launch puts back" cp.txt'
sed -i 's|"sleep 30; echo B > out.txt"|"echo partial > out.txt; exit 3"|' wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s3.json 2> s3.err
"$kanit" clean -d . --keep 1 > /dev/null
check "a killed launch's earlier output comes back before the next launch, is not taken for a copy, and survives clean --keep" '! grep -q "a copy of" s3.err && [ "$(cat out.txt)" = A ] && [ "$(jq -c "select(.event == \"output_restored\")" "$(last_launch)/events.jsonl" | wc -l)" = 2 ]'

new crash-holder
mkdir ref && head -c $((1024 * 1024)) /dev/urandom > ref/index.bin
{ header crash-holder
  printf '[shared.ref]\npath = "ref"\n\n[[rules]]\nname = "use"\ninput = ["ref/index.bin"]\noutput = ["u.txt"]\nshell = "sleep 30; touch u.txt"\n[rules.resources]\nthreads = 1\nmemory = "64M"\nshared = ["ref"]\n'
} > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s.json 2> /dev/null &
engine=$!
wait_until 50 'grep -qs task_started .kanit/launches/*/events.jsonl'
holder=$(jq -r 'select(.event == "shared_loading") | .pid' .kanit/launches/*/events.jsonl)
kill -KILL $engine
wait $engine 2> /dev/null
wait_until 20 '! alive "$holder"'
check "without isolation, a shared input's holder ends with a killed engine" '[ -n "$holder" ] && ! alive "$holder"'
[ -n "$holder" ] && alive "$holder" && kill -KILL "$holder"

new cancel-interrupt
{ header cancel-interrupt; rule t '[]' '["t.txt"]' '"trap \"\" TERM; sleep 4; touch t.txt"'; } > wf.toml
"$kanit" run wf.toml --no-isolation --grace 3 --json > s.json 2> err.txt &
engine=$!
wait_until 50 'jq -e "select(.event == \"task_started\")" "$(last_launch)/events.jsonl" > /dev/null 2>&1'
"$kanit" control -d . cancel > /dev/null
sleep 1.2
kill -INT $engine
wait $engine
check "an interrupt after control cancel keeps the grace period" 'grep -q "the launch is already stopping" err.txt && ! grep -q "killing running tasks" err.txt'

new control-startup
{ header control-startup; rule s '[]' '["s.txt"]' '"sleep 3; touch s.txt"'; } > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s.json 2> /dev/null &
engine=$!
for _ in $(seq 400); do "$kanit" control -d . cancel > /dev/null 2>&1 && break; done
wait $engine
check "a cancel sent while the launch starts is applied" '[ ! -e s.txt ] && [ "$(jq -r .status s.json)" = interrupted ]'

new control-ending
{ header control-ending; rule v '[]' '["v.txt"]' '"touch v.txt"' 'version = "sleep 8; echo v1"'; } > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s.json 2> /dev/null &
engine=$!
wait_until 150 'jq -e "select(.event == \"launch_ending\")" .kanit/launches/*/events.jsonl > /dev/null 2>&1'
"$kanit" control -d . cancel > c.out 2> c.err
crc=$?
echo "stop v" >> "$(last_launch)/control"
wait $engine
check "a command sent while the launch ends is refused or answered, never applied" '[ $crc = 1 ] && grep -q "the newest launch is ending and applies no more commands" c.err && [ "$(jq -r .status s.json)" = completed ] && jq -e "select(.event == \"control\" and .command == \"stop\" and .result == \"the launch is ending\")" "$(last_launch)/events.jsonl" > /dev/null'

new replaced-binary
mkdir ref && head -c $((1024 * 1024)) /dev/urandom > ref/index.bin
{ header replaced-binary
  rule first '[]' '["w.txt"]' '"sleep 1; touch w.txt"'
  printf '[shared.ref]\npath = "ref"\n\n[[rules]]\nname = "use"\ninput = ["ref/index.bin", "w.txt"]\noutput = ["u.txt"]\nshell = "touch u.txt"\n[rules.resources]\nthreads = 1\nmemory = "64M"\nshared = ["ref"]\n'
} > wf.toml
cp "$kanit" ./kanit
./kanit run wf.toml --no-isolation --max-threads 1 --max-memory 1G -q --json > s.json 2> err.txt &
engine=$!
wait_until 50 'grep -qs task_started .kanit/launches/*/events.jsonl'
cp ./kanit ./kanit.new && mv ./kanit.new ./kanit
wait $engine
check "a launch whose binary is replaced while it runs still starts its guard and holders" '[ "$(status_of s.json completed)" = 2 ] && [ ! -s err.txt ]'

new keeper-ends
{ header keeper-ends; rule a '[]' '["a.txt"]' '"sleep 2; touch a.txt"'; } > wf.toml
for mode in netns guard; do
  if [ $mode = netns ]; then "$kanit" run wf.toml "${iso[@]}" -q --json > $mode.json 2> $mode.err &
  else "$kanit" run wf.toml --no-isolation --rerun -q --json > $mode.json 2> $mode.err & fi
  engine=$!
  keeper=""
  for _ in $(seq 50); do keeper=$(ps -o pid=,args= --ppid $engine | awk -v want="__$mode" '$3 == want {print $1}'); [ -n "$keeper" ] && break; sleep 0.1; done
  [ -n "$keeper" ] && kill -KILL "$keeper"
  wait $engine
  echo "$keeper" > $mode.pid
done
check "a run notes that its network holder or guard ended, and its rule goes on" '[ -s netns.pid ] && [ "$(status_of netns.json completed)" = 1 ] && grep -q "network holder ended" netns.err && [ -s guard.pid ] && [ "$(status_of guard.json completed)" = 1 ] && grep -q "guard of tasks without isolation ended" guard.err && [ "$(grep -c "\"event\":\"\(network_holder\|guard\)_ended\"" .kanit/launches/*/events.jsonl | awk -F: "{ n += \$2 } END { print n }")" = 2 ]'

new lock
{ header lock; rule slow '[]' '["done.txt"]' '"echo started > started.txt; sleep 2; echo done > done.txt"'; } > wf.toml
"$kanit" run wf.toml --max-threads 1 --max-memory 128M -q --json > first.json &
first=$!
wait_until 100 '[ -f started.txt ]'
"$kanit" run wf.toml --max-threads 1 --max-memory 128M -q --json > second.json 2> err.txt
rc=$?
"$kanit" clean -d . --keep 0 > /dev/null 2> clean.err
clean_rc=$?
wait $first
check "a second run and clean are refused while a launch holds the lock" '[ $rc = 1 ] && grep -q "another launch is running in" err.txt && [ $clean_rc != 0 ] && grep -q "a launch is running in" clean.err && [ "$(status_of first.json completed)" = 1 ]'
fi

# --- Admission ---

if want admission; then
new disk-floor
{ header disk-floor; rule small '[]' '["s.txt"]' '"echo ok > s.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" --min-free-disk 1024T -q --json > s.json 2> err.txt
rc=$?
"$kanit" run wf.toml "${iso[@]}" --min-free-disk 0 -q --json > s0.json 2> err0.txt
check "a floor above the free space holds every rule and stops the launch with the space and the floor, and 0 turns the floor off" '[ $rc = 1 ] && jq -r .error s.json | grep -q "waits for disk with nothing running" && [ "$(status_of s0.json completed)" = 1 ] && [ -f s.txt ]'

new disk-shared
echo ref > ref.txt
printf '[workflow]\nname = "disk-shared"\nversion = "1"\n\n[shared.ref]\npath = "ref.txt"\n\n[[rules]]\nname = "a"\ninput = []\noutput = ["a.txt"]\nshell = "cat ref.txt > a.txt"\n[rules.resources]\nmemory = "64M"\nshared = ["ref"]\n\n[[rules]]\nname = "b"\ninput = []\noutput = ["b.txt"]\nshell = "cat ref.txt > b.txt"\ndisk = "1024T"\n[rules.resources]\nmemory = "64M"\nshared = ["ref"]\n' > wf.toml
timeout 60 "$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
rc=$?
check "a rule held back by disk stops the launch while the shared input it needs stays loaded" '[ $rc = 1 ] && [ "$(status_of s.json completed)" = 1 ] && jq -r .error s.json | grep -q "rule b cannot start: it waits for disk with nothing running" && grep -q "\"shared_released\"" "$(last_launch)/events.jsonl"'

new disk-reserve
need=$(( $(df -Pm . | awk 'NR == 2 { print $4 }') * 3 / 5 ))M
{ header disk-reserve
  for i in 1 2; do
    printf '[[rules]]\nname = "d%s"\noutput = ["d%s.txt"]\nshell = "date +%%s.%%N > d%s.txt; sleep 0.5; date +%%s.%%N >> d%s.txt"\ndisk = "%s"\n[rules.resources]\nthreads = 1\nmemory = "64M"\n\n' $i $i $i $i "$need"
  done
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --min-free-disk 0 -q --json > s.json
overlap=$(cat d1.txt d2.txt | paste - - | sort -n | awk 'NR > 1 && $1 < prev { o = 1 } { prev = $2 } END { print o + 0 }')
check "two rules whose disk requests do not fit together run one after the other, and the wait names disk" '[ "$(status_of s.json completed)" = 2 ] && [ "$overlap" = 0 ] && grep -q "\"reason\":\"disk\"" "$(last_launch)/events.jsonl"'

new groups
{ printf '[workflow]\nname = "groups"\nversion = "1"\n\n[resource_groups.disk]\nmax = 1\n\n'
  for i in 1 2 3; do
    printf '[[rules]]\nname = "g%s"\ninput = []\noutput = ["g%s.txt"]\nshell = "date +%%s.%%N > g%s.txt; sleep 0.3; date +%%s.%%N >> g%s.txt"\n[rules.resources]\nthreads = 1\nmemory = "64M"\ngroups = { disk = 1 }\n\n' $i $i $i $i
  done
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
overlap=$(cat g1.txt g2.txt g3.txt | paste - - | sort -n | awk 'NR > 1 && $1 < prev { o = 1 } { prev = $2 } END { print o + 0 }')
waited=$(jq -r '[.queue.reasons[] | select(.reason == "group:disk") | .seconds] | add // 0' "$(last_launch)"/attempts/g*/001/record.json | awk '{ s += $1 } END { print (s > 0.5) }')
check "real processes of a group of size 1 never overlap, and the wait is recorded with its reason" '[ "$overlap" = 0 ] && [ "$(status_of s.json completed)" = 3 ] && [ "$waited" = 1 ] && grep -q "\"reason\":\"group:disk\"" "$(last_launch)/events.jsonl"'

new budget
{ header toolarge; rule big '[]' '["b.txt"]' '"true"'; } | sed 's/memory = "64M"/memory = "8G"/' > big.toml
"$kanit" run big.toml --max-memory 1G -q > /dev/null 2> err.txt
rc=$?
"$kanit" plan big.toml --budget --max-memory 1G > pb-big.txt
pbig=$?
{ header reuse-budget; rule big '[]' '["b.txt"]' '"touch b.txt"' 'threads = 2'; } | sed 's/^threads = 1$//; s/memory = "64M"/memory = "1G"/' > wf.toml
"$kanit" run wf.toml --no-isolation --max-threads 2 --max-memory 2G -q --json > s1.json
"$kanit" plan wf.toml --budget --max-threads 1 --max-memory 100M > pb-reused.txt
preused=$?
"$kanit" run wf.toml --no-isolation --max-threads 1 --max-memory 100M -q --json > s2.json
rrc=$?
{ header sizes; rule r '[]' '["r.txt"]' '"touch r.txt"'; } > small.toml
"$kanit" run small.toml --no-isolation --max-memory 1024T -q --json > s3.json 2> s3.err
mrc=$?
check "a rule larger than the budget is refused before the run and fails plan --budget; a reusable launch fits any budget in both; a 1024T budget runs unless the caller's cgroup is smaller" '[ $rc = 2 ] && grep -q "needs 8192 MiB" err.txt && [ $pbig = 1 ] && [ $preused = 0 ] && [ $rrc = 0 ] && [ "$(status_of s2.json reused)" = 1 ] && { [ $mrc = 0 ] || { [ $mrc = 2 ] && grep -q "the cgroup kanit starts in allows" s3.err; }; }'

new shared-sizes
{ header shared-sizes
  printf '[shared.ref]\npath = "missing-ref"\n\n[shared.spare]\npath = "absent-spare"\n\n'
  rule r '[]' '["r.txt"]' '"touch r.txt"'; echo 'shared = ["ref"]'
  rule u '[]' '["u.txt"]' '"touch u.txt"'
} > wf.toml
"$kanit" run wf.toml --no-isolation --target u -q --json > su.json 2> /dev/null
urc=$?
check "a launch measures only the shared inputs its rules use" '[ $urc = 0 ] && [ "$(status_of su.json completed)" = 1 ]'

new dispatch
{ header dispatch; for i in $(seq 30); do rule "t$i" '[]' "[\"t$i.txt\"]" "\"touch t$i.txt\""; done; } > wf.toml
"$kanit" run wf.toml --max-threads 2 --max-memory 1G -q --json > s.json
cat "$(last_launch)"/attempts/*/001/record.json | jq -s '[.[] | .queue.reasons | map({(.reason): .seconds}) | add // {}]' > waits.json
check "a wait for threads ends when a thread is free; the engine's own time after it counts as starting" '[ "$(status_of s.json completed)" = 30 ] && jq -e "map(select(.threads)) | length > 0 and all(.starting > 0)" waits.json > /dev/null'

new shared
mkdir ref && head -c $((64 * 1024 * 1024)) /dev/urandom > ref/index.bin
sync ref/index.bin && dd if=ref/index.bin iflag=nocache count=0 status=none
{ printf '[workflow]\nname = "shared"\nversion = "1"\n\n[shared.ref]\npath = "ref"\n\n'
  for i in 1 2; do
    printf '[[rules]]\nname = "use%s"\ninput = ["ref/index.bin"]\noutput = ["u%s.txt"]\nshell = "cksum ref/index.bin > u%s.txt; cg=$(sed -n \\"s/^0:://p\\" /proc/self/cgroup); cat /sys/fs/cgroup${cg%%/*}/memory.low > u%s.low; sleep 0.5"\n[rules.resources]\nthreads = 1\nmemory = "100M"\nshared = ["ref"]\n\n' $i $i $i $i
  done
} > wf.toml
"$kanit" run wf.toml --max-threads 4 --max-memory 300M -q --json > s.json
ev="$(last_launch)/events.jsonl"
both=$(jq -r 'select(.event == "task_started") | .rule' "$ev" | wc -l)
check "a shared input is loaded once and both users fit when it is counted once" '[ "$(status_of s.json completed)" = 2 ] && [ "$(grep -c shared_loaded "$ev")" = 1 ] && [ "$both" = 2 ]'
held=$(jq -r 'select(.event == "shared_loaded") | .holder_file_bytes' "$ev")
peak=$(jq -r '.cgroup.file' "$(last_launch)/attempts/use1/001/record.json")
check "the holder group carries the shared page cache, not the user tasks" '[ "$held" -ge $((60 * 1024 * 1024)) ] && [ "$peak" -lt $((8 * 1024 * 1024)) ]'
check "the run's scope protects the shared input's size from reclaim" 'jq -e "select(.event == \"memory_protected\") | select(.ok and .memory_low_mib == 64)" "$ev" > /dev/null && [ "$(cat u1.low)" = $((64 * 1024 * 1024)) ]'
mkdir piped && echo x > piped/a.txt && mkfifo piped/pipe
printf '[workflow]\nname = "shared"\nversion = "1"\n\n[shared.piped]\npath = "piped"\n\n[[rules]]\nname = "p"\noutput = ["p.txt"]\nshell = "touch p.txt"\n[rules.resources]\nmemory = "64M"\nshared = ["piped"]\n' > fifo.toml
timeout 20 "$kanit" run fifo.toml "${iso[@]}" -q --json > f.json 2> f.err
frc=$?
check "a FIFO in a shared input refuses the launch with its path, without waiting for a writer" '[ $frc = 2 ] && grep -q "shared input piped (piped): $PWD/piped/pipe is not a regular file" f.err'
mkdir many && for i in $(seq 200); do echo "$i" > "many/f$i"; done
printf '[workflow]\nname = "shared"\nversion = "1"\n\n[shared.many]\npath = "many"\n\n[[rules]]\nname = "m"\noutput = ["m.txt"]\nshell = "touch m.txt"\n[rules.resources]\nmemory = "64M"\nshared = ["many"]\n' > many.toml
(ulimit -n 128; "$kanit" run many.toml "${iso[@]}" -q --json > m.json 2> m.err)
check "a shared input of more files than the descriptor limit loads" '[ "$(status_of m.json completed)" = 1 ] && grep -q "\"shared_loaded\"" "$(last_launch)/events.jsonl"'

new shared-built
size=48M
built() {
  printf '[workflow]\nname = "shared-built"\nversion = "1"\n\n[shared.ix]\npath = "idx"\n\n[[rules]]\nname = "index"\noutput = ["idx/part.bin"]\nshell = "head -c %s /dev/urandom > idx/part.bin"\nmemory = "32M"\n\n' "$size"
  for i in 1 2 3; do
    printf '[[rules]]\nname = "use%s"\noutput = ["u%s.txt"]\nshell = "cksum idx/part.bin > u%s.txt; sleep 0.3"\n[rules.resources]\nmemory = "32M"\nshared = ["ix"]\n\n' $i $i $i
  done
}
built > wf.toml
"$kanit" plan wf.toml --budget --max-threads 4 --max-memory 200M > pb.txt
prc=$?
"$kanit" run wf.toml --max-threads 4 --max-memory 200M -q --json > s1.json
ev="$(last_launch)/events.jsonl"
check "an index that a rule writes is shared by its users in the same launch: loaded once after it, measured then, and protected" '[ $prc = 0 ] && grep -q "^shared ix: measured once rule index has written it$" pb.txt && [ "$(status_of s1.json completed)" = 4 ] && [ "$(grep -c "\"shared_loaded\"" "$ev")" = 1 ] && [ "$(jq -r "select(.event == \"shared_loading\") | .bytes" "$ev")" = $((48 * 1024 * 1024)) ] && jq -e "select(.event == \"memory_protected\") | select(.ok and .memory_low_mib == 48)" "$ev" > /dev/null && [ "$(sort -u u1.txt u2.txt u3.txt | wc -l)" = 1 ]'
"$kanit" run wf.toml --max-threads 4 --max-memory 200M -q --json > s2.json
size=96M; built > wf.toml
"$kanit" run wf.toml --max-threads 4 --max-memory 200M -q --json > s3.json
ev="$(last_launch)/events.jsonl"
check "a built index is reused with its users, and one built again at another size is measured again" '[ "$(status_of s2.json reused)" = 4 ] && [ "$(status_of s3.json completed)" = 4 ] && [ "$(jq -r "select(.event == \"shared_loading\") | .bytes" "$ev")" = $((96 * 1024 * 1024)) ]'
size=180M; built > wf.toml
"$kanit" run wf.toml --max-threads 4 --max-memory 200M -k -q --json > s4.json 2> /dev/null
rc=$?
check "an index that turns out larger than the budget fails its users with both sizes, and keeps the index" '[ $rc = 1 ] && [ "$(status_of s4.json completed)" = 1 ] && [ "$(status_of s4.json failed)" = 3 ] && jq -r ".failures[0].reason" s4.json | grep -q "^it needs 1 thread and 212 MiB, 180 MiB of it for shared input ix; the run allows 4 threads and 200 MiB$" && ! grep -q "\"shared_loading\"" "$(last_launch)/events.jsonl"'
"$kanit" run wf.toml --max-threads 4 --max-memory 300M -q --json > s5.json
check "a larger budget then runs only the users of the index" '[ "$(status_of s5.json completed)" = 3 ] && [ "$(status_of s5.json reused)" = 1 ]'

new shared-lost
head -c 1M /dev/zero > ref.bin
{ header shared-lost
  printf '[shared.ref]\npath = "ref.bin"\n\n'
  rule a '[]' '["a.txt"]' '"sleep 1; touch a.txt"'; echo 'shared = ["ref"]'
  rule c '["a.txt"]' '["c.txt"]' '"sleep 1; touch c.txt"'
  rule b '["c.txt"]' '["b.txt"]' '"touch b.txt"'; echo 'shared = ["ref"]'
} > wf.toml
"$kanit" run wf.toml --no-isolation --max-threads 4 --max-memory 1G -q --json > s.json 2> err.txt &
wait_until 50 'grep -q "\"shared_loaded\"" .kanit/launches/*/events.jsonl 2> /dev/null'
kill -KILL "$(jq -r 'select(.event == "shared_loading") | .pid' .kanit/launches/*/events.jsonl)"
wait $!
check "a shared input whose holder is killed fails no rule and loads again for the next one" '[ "$(status_of s.json completed)" = 3 ] && [ "$(grep -c "\"shared_loaded\"" "$(last_launch)/events.jsonl")" = 2 ] && jq -e "select(.event == \"shared_released\") | select(.reason == \"the holder ended\")" "$(last_launch)/events.jsonl" > /dev/null'

new samples
{ header samples; rule busy '[]' '["b.txt"]' '"x=$(head -c 100M /dev/zero | tr -c a a); timeout 6 sh -c \"while :; do :; done\" || true; touch b.txt"' | sed 's/memory = "64M"/memory = "512M"/'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
check "run samples show the CPU in use, and the record keeps the pressure totals and the largest anonymous memory sampled while it ran" 'jq -e "select(.event == \"sample\") | select(.cpu_cores_used > 0.5)" "$(last_launch)/events.jsonl" > /dev/null && jq -e ".cgroup.cpu_some_us != null and .cgroup.io_some_us != null" "$(last_launch)/attempts/busy/001/record.json" > /dev/null && jq -e ".cgroup.anon_peak >= 90 * 1048576 and (.cgroup | has(\"anon\") | not)" "$(last_launch)/attempts/busy/001/record.json" > /dev/null'

new idle
{ header idle; rule hand '[]' '["h.txt"]' '"systemd-run --user --wait -q timeout 1.5 sh -c \"while :; do :; done\" || true; touch h.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
"$kanit" report -d . --bottlenecks > b.txt
check "work handed to another supervisor is reported as idle" '[ "$(status_of s.json completed)" = 1 ] && grep -q "handed its work to a process outside its cgroup" b.txt'

new slice
{ header slice; rule a '[]' '["a.txt"]' '"touch a.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" --slice kanit-validation.slice -q --json > s.json
check "--slice places the run in the named slice and the summary has the engine's cost" 'jq -r "select(.event == \"launch_started\") | .cgroup" "$(last_launch)/events.jsonl" | grep -q "/kanit-validation.slice/" && jq -e ".engine_cost.cpu_s > 0 and .engine_cost.max_rss_mib > 0" s.json > /dev/null'

new outer-scope
{ header outer-scope; rule a '[]' '["a.txt"]' '"touch a.txt"'; } > wf.toml
systemd-run --user --scope -q "$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
check "a run started directly by systemd-run --scope gets a scope of its own" '[ "$(status_of s.json completed)" = 1 ] && [ ! -s err.txt ]'
systemd-run --user --scope -q -p MemoryMax=512M "$kanit" run wf.toml --rerun -q --json > capped.json 2> capped.err
capped_mib=$(jq -r 'select(.event == "launch_started") | .max_memory_mib' "$(last_launch)/events.jsonl")
systemd-run --user --scope -q -p MemoryMax=512M "$kanit" run wf.toml --max-memory 1G -q --json > over.json 2> over.err
over_rc=$?
check "a run inside a caller's memory limit takes three quarters of it as its default budget and refuses a larger one" '[ "$(status_of capped.json completed)" = 1 ] && [ "$capped_mib" = 384 ] && [ $over_rc = 2 ] && grep -q "is more than the 512 MiB the cgroup kanit starts in allows" over.err'
systemd-run --user --scope -q -p MemoryMax=2G "$kanit" run wf.toml --rerun -q --json > handed.json 2> handed.err
handed_mib=$(jq -r 'select(.event == "launch_started") | .max_memory_mib' "$(last_launch)/events.jsonl")
check "an isolated run keeps the budget its caller's limit gives, not one from its own scope" '[ "$(status_of handed.json completed)" = 1 ] && [ "$handed_mib" = 1536 ]'

new stage-marker
{ header stage-marker; rule a '[]' '["a.txt"]' '"cat /proc/self/cgroup > a.txt"'; } > wf.toml
KANIT_STAGE=inner "$kanit" run wf.toml "${iso[@]}" -q --json > s1.json
scope1=$(jq -r 'select(.event == "launch_started") | .cgroup' "$(last_launch)/events.jsonl")
KANIT_STAGE=inner:kanit-1-1 "$kanit" run wf.toml "${iso[@]}" --rerun -q --json > s2.json
scope2=$(jq -r 'select(.event == "launch_started") | .cgroup' "$(last_launch)/events.jsonl")
check "an inherited isolation marker does not skip the run's scope, and the records directory is private" '[ "$(status_of s1.json completed)" = 1 ] && [[ "$scope1" == */kanit-*.scope* ]] && [ "$(status_of s2.json completed)" = 1 ] && [[ "$scope2" == */kanit-*.scope* ]] && [[ "$scope2" != */kanit-1-1.scope* ]] && [ "$(stat -c %a .kanit)" = 700 ]'

new launcher-args
mkdir bin
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > args.txt\n' > bin/systemd-run
chmod +x bin/systemd-run
{ header launcher-args; rule a '[]' '["a.txt"]' '"touch a.txt"'; } > wf.toml
cp wf.toml 'w$x.toml'
PATH="$PWD/bin:$PATH" "$kanit" run wf.toml > /dev/null 2>&1 && mv args.txt plain.txt
PATH="$PWD/bin:$PATH" "$kanit" run 'w$x.toml' > /dev/null 2>&1 && mv args.txt dollar.txt
check "the launcher asks systemd-run to keep \$ literal only for an argument that holds one" '[ -s plain.txt ] && ! grep -q -- --expand-environment plain.txt && grep -qx -- --expand-environment=no dollar.txt && grep -qx "w\$x.toml" dollar.txt'

new podman-failure
mkdir broken absent
printf '#!/bin/sh\necho "Error: database is locked" >&2\nexit 125\n' > broken/podman
printf '#!/bin/sh\n[ "$2" = exists ] && exit 1\necho "Error: no such image" >&2\nexit 125\n' > absent/podman
chmod +x broken/podman absent/podman
{ header podman-failure; rule a '[]' '["a.txt"]' '"touch a.txt"' 'container = "quay.io/x/tool:1"'; } > wf.toml
PATH="$PWD/broken:$PATH" "$kanit" run wf.toml --no-isolation -q > /dev/null 2> broken.txt
brc=$?
PATH="$PWD/absent:$PATH" "$kanit" run wf.toml --no-isolation -q > /dev/null 2> absent.txt
arc=$?
check "a failing Podman is named as failing, not as a missing image" '[ $brc = 2 ] && grep -q "podman image inspect quay.io/x/tool:1 failed" broken.txt && ! grep -q "not available locally" broken.txt && [ $arc = 2 ] && grep -q "not available locally" absent.txt'
fi

# --- Inputs ---

if want inputs; then
new log-folder
mkdir logs && echo old > logs/old.txt
{ header log-folder
  rule write '[]' '["w.txt"]' '"sleep 0.5; echo said; touch w.txt"' | sed 's/^name = "write"/&\nlog = "logs\/write.log"/'
  rule read '["logs"]' '["r.txt"]' '"cat logs/* > r.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
check "a rule that reads a folder waits for the rule whose log lies in it" '[ "$(status_of s.json completed)" = 2 ] && grep -qx said r.txt && grep -qx old r.txt'

new check-reads
echo hello > data.txt
{ header check-reads
  rule qc '[]' '["qc/stats.txt"]' '"mkdir -p qc && echo 5 > qc/stats.txt"'
  rule report '["data.txt"]' '["report.txt"]' '"cat data.txt qc/stats.txt > report.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --check-reads -q --json > s.json 2> err.txt
rc=$?
check "a check run reruns one rule at a time and fails, naming each file a rule reads without declaring it" '[ $rc = 1 ] && [ "$(status_of s.json completed)" = 2 ] && jq -r .error s.json | grep -q "found 1 undeclared read" && jq -e "select(.event == \"undeclared_read\") | .rule == \"report\" and .path == \"qc/stats.txt\"" "$(last_launch)/events.jsonl" > /dev/null'
mkdir one && cd one && echo hello > data.txt
{ header check-one
  rule qc '[]' '["qc/stats.txt"]' '"mkdir -p qc && date +%N > qc/stats.txt"'
  rule report '["data.txt"]' '["report.txt"]' '"cat data.txt qc/stats.txt > report.txt; date +%N > part; cat part >> report.txt; rm part"'
  rule after '["report.txt"]' '["after.txt"]' '"cat report.txt > after.txt"'
} > one.toml
"$kanit" run one.toml "${iso[@]}" -q -t qc > /dev/null 2>&1
"$kanit" run one.toml "${iso[@]}" -q > /dev/null 2>&1
sum=$(cat report.txt after.txt qc/stats.txt | sha256sum)
"$kanit" run one.toml "${iso[@]}" --check-reads --rerun-rule report -q --json > one.json 2> one.err
orc=$?
"$kanit" plan one.toml > one-plan.txt 2> one-note.txt
check "a check of one rule runs only that rule, names what it reads but not its own temporary file, and leaves every result as it was" '[ $orc = 1 ] && [ "$(jq -c "[.counts.completed, .counts.reused, .previous_bytes]" one.json)" = "[1,2,0]" ] && [ "$(grep -c "without declaring it" one.err)" = 1 ] && grep -q "reads qc/stats.txt without declaring it" one.err && [ "$(cat report.txt after.txt qc/stats.txt | sha256sum)" = "$sum" ] && grep -q "^0 to run, 3 to reuse" one-plan.txt && [ ! -s one-note.txt ]'
sed -i 's/cat data.txt qc/cat data.txt data.txt qc/' one.toml
"$kanit" run one.toml "${iso[@]}" --check-reads --rerun-rule report -q --json > one2.json 2> /dev/null
check "a check of a rule whose command changed keeps its new result, and the rules after it run" '[ "$(jq -c "[.counts.completed, .counts.reused]" one2.json)" = "[2,1]" ] && [ "$(grep -c hello report.txt)" = 2 ]'
cd ..
echo ref > ref.txt
printf '[workflow]\nname = "check-reads"\nversion = "1"\n\n[shared.ref]\npath = "ref.txt"\n\n[[rules]]\nname = "a"\noutput = ["a.txt"]\nshell = "echo a > a.txt"\n[rules.resources]\nmemory = "64M"\n\n[[rules]]\nname = "b"\ninput = ["a.txt"]\noutput = ["b.txt"]\nshell = "cat a.txt ref.txt > b.txt"\n[rules.resources]\nmemory = "64M"\nshared = ["ref"]\n\n[[rules]]\nname = "c"\ninput = ["b.txt"]\noutput = ["c.txt"]\nshell = "cat b.txt > c.txt; sleep 0.5"\n[rules.resources]\nmemory = "64M"\n' > between.toml
"$kanit" run between.toml "${iso[@]}" --check-reads -q --json > s2.json 2> err2.txt
rc2=$?
check "a check run charges no read of kanit's own to a rule, such as a shared input loading or stopping" '[ $rc2 = 0 ] && [ "$(status_of s2.json completed)" = 3 ] && ! grep -q "\"undeclared_read\"" "$(last_launch)/events.jsonl"'
mkdir locked && chmod 000 locked
"$kanit" run between.toml "${iso[@]}" --check-reads -q --json > s3.json 2> err3.txt
rc3=$?
chmod 755 locked
check "a check run warns about a directory it cannot watch" '[ $rc3 = 0 ] && grep -q "could not watch 1 directory" err3.txt'
new input-errors
mkdir -p deep/locked && chmod 000 deep/locked
{ header input-errors; rule r '["deep"]' '["r.txt"]' '"touch r.txt"'; } > wf.toml
"$kanit" run wf.toml --no-isolation -q --json > s.json 2> r.err
rrc=$?
chmod 755 deep/locked
check "an input that cannot be read refuses the launch, which keeps its summary" '[ $rrc = 2 ] && grep -q "deep/locked: permission denied" r.err && [ "$(jq -r .status s.json)" = refused ]'

new plan-missing
{ header plan-missing; rule count '["reads/s9.txt"]' '["c.txt"]' '"wc -l reads/s9.txt > c.txt"'; } > wf.toml
"$kanit" plan wf.toml > /dev/null 2> plan.err
prc=$?
"$kanit" plan wf.toml --budget > /dev/null 2> pb.err
pbrc=$?
check "plan, with or without --budget, fails as run would for a missing input" '[ $prc = 1 ] && grep -q "run would refuse this launch: 1 rule with a missing input" plan.err && [ $pbrc = 1 ] && grep -q "run would refuse this launch: 1 rule with a missing input" pb.err'

new manifest
echo data > ext.txt
{ header manifest; rule m '["ext.txt"]' '["m.txt"]' '"cp ext.txt m.txt"'; } > wf.toml
good=$(sha256sum ext.txt | cut -d" " -f1)
printf '{"%s": "sha256:%s"}\n' "$PWD/ext.txt" "$good" > good.json
printf '{"%s": "sha256:%s"}\n' "$PWD/ext.txt" "$(printf 0%.0s {1..64})" > bad.json
"$kanit" run wf.toml "${iso[@]}" -q --input-manifest bad.json --json > bad-run.json 2> err.txt
rc=$?
"$kanit" run wf.toml "${iso[@]}" -q --input-manifest good.json --json > s.json
check "a wrong manifest digest refuses the run, and a matching one runs" '[ $rc = 1 ] && grep -q "does not match its manifest digest" err.txt && [ "$(status_of s.json completed)" = 1 ]'
touch ext.txt
"$kanit" run wf.toml "${iso[@]}" -q --input-manifest good.json --json > touched.json
check "a touched manifest input with the same bytes is read once and its rule reused" '[ "$(status_of touched.json reused)" = 1 ] && jq -e "select(.event == \"inputs_checked\") | select(.files_read == 1)" "$(last_launch)/events.jsonl" > /dev/null'
"$kanit" status -d . --launch "$(jq -r .launch bad-run.json)" --json > refused-status.json
"$kanit" plan wf.toml --input-manifest bad.json > /dev/null 2> plan-bad.err
pbad=$?
check "a refused launch is recorded and shown by status, and plan refuses the manifest as run does" 'jq -e ".status == \"refused\" and (.error | test(\"manifest\"))" refused-status.json > /dev/null && [ $pbad = 1 ] && grep -q "inputs do not match the input manifest" plan-bad.err'

new during
echo x > in.txt
{ header during
  rule reader '["in.txt"]' '["r.txt"]' '"cat in.txt > r.txt"' 'priority = 10'
  rule writer '[]' '["w.txt"]' '"sleep 0.2; echo y >> in.txt; touch w.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --json > s.json 2> err.txt
check "an input changed during the run fails the launch, and the log has a row for the rule" 'jq -e ".error | test(\"changed during the run\")" s.json > /dev/null && grep -qE "1/2  FAIL +reader .*its inputs changed while the launch ran$" err.txt'

new environment
{ header environment
  rule env '[]' '["out.txt"]' '"env > env.txt; test -z \"${OPENAI_API_KEY:-}${AWS_SECRET_ACCESS_KEY:-}${BASH_ENV:-}\" && test \"$KANIT_THREADS\" = 1 && echo clean > out.txt"'
} > wf.toml
OPENAI_API_KEY=canary AWS_SECRET_ACCESS_KEY=canary BASH_ENV=/nonexistent "$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> err.txt
check "credentials and shell start-up variables do not reach rules" '[ "$(status_of s.json completed)" = 1 ] && [ "$(cat out.txt)" = clean ]'

if command -v python3 > /dev/null; then
new network
python3 -I -m http.server --bind 127.0.0.1 0 > server.log 2>&1 &
server=$!
wait_until 50 'port=$(grep -o "port [0-9]*" server.log | grep -o "[0-9]*"); [ -n "$port" ]'
{ header network
  rule net '[]' '["out.txt"]' "\"if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then echo reached > out.txt; else echo blocked > out.txt; fi\""
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json
kill $server; wait $server 2>/dev/null
{ header loopback; rule lo '[]' '["lo.txt"]' "\"id -u > lo.txt; python3 -I -c 'import socket; s = socket.socket(); s.bind((\\\"127.0.0.1\\\", 0)); s.listen(); socket.create_connection(s.getsockname()); print(\\\"ok\\\")' >> lo.txt\""; } > lo.toml
"$kanit" run lo.toml "${iso[@]}" -q --json > lo.json
check "a rule cannot reach a listener on the host's loopback, runs as the user and has its own loopback" '[ "$(cat out.txt)" = blocked ] && [ "$(head -1 lo.txt)" = "$(id -u)" ] && [ "$(tail -1 lo.txt)" = ok ]'
else skip "network and loopback (needs python3)"; fi
fi

# --- Commands ---

if want commands; then
new closed-pipe
{ header closed-pipe; for i in $(seq 900); do rule "a-rule-with-a-long-name-$i" '[]' "[\"out/a-file-with-a-long-name-$i.txt\"]" '"true"'; done; } > wf.toml
"$kanit" graph wf.toml --layer all --format json 2> err.txt | head -c 1 > first.txt
check "a command whose reader stops early ends without a message" '[ "$(cat first.txt)" = "{" ] && [ ! -s err.txt ]'
"$kanit" graph wf.toml > /dev/full 2> full1.txt
frc=$?
mkdir locked && cp wf.toml locked/ && chmod 555 locked
"$kanit" run locked/wf.toml "${iso[@]}" -q > /dev/null 2> locked.txt
lrc=$?
chmod 755 locked
check "a command that the system stops says why, and names the path" '[ $frc = 1 ] && [ "$(cat full1.txt)" = "kanit: graph stopped: no space left on the device" ] && [ $lrc = 1 ] && [ "$(cat locked.txt)" = "kanit: run stopped: $PWD/locked/.kanit: permission denied, or a read-only file system" ]'

new init
"$kanit" init > init.txt
"$kanit" validate --inputs > inputs.txt
irc=$?
mkdir data && seq 5 > data/S1.txt
"$kanit" init 2> again.txt
rc=$?
"$kanit" run workflow.toml "${iso[@]}" -q --json > s.json
check "init writes a starter workflow that runs, and never overwrites" '[ $rc = 2 ] && grep -q "does not overwrite" again.txt && [ "$(status_of s.json completed)" = 2 ] && [ "$(cat out/report.txt)" = "lines: 5" ]'
"$kanit" validate > default.txt
check "WORKFLOW defaults to workflow.toml, and validate --inputs exits 1 for a missing input" 'grep -q "^valid: " default.txt && [ $irc = 1 ] && grep -q "^missing input of rule " inputs.txt'
mkdir tpl && cd tpl && mkdir data && seq 3 > data/S1.txt && seq 4 > data/S2.txt
"$kanit" init --template > init.txt
"$kanit" prepare > prep.txt
"$kanit" run "${iso[@]}" -q --json > s.json
check "init --template writes a template and sample sheet that prepare and run" '[ "$(status_of s.json completed)" = 3 ] && [ "$(cat out/report.txt)" = "$(printf "3\n4")" ]'
cd ..
completions() { PATH="$(dirname "$kanit"):$PATH" bash -c "source <(kanit completion bash); COMP_WORDS=($1); COMP_CWORD=$2; _kanit; IFS='|'; echo \"\${COMPREPLY[*]}\""; }
"$kanit" init "my flow.toml" > /dev/null && touch "zz b.txt"
check "bash completion offers rule names and STEP/SAMPLE, options, control commands and launch IDs, and keeps names with a space whole" '[ "$(completions "kanit run workflow.toml -t \"\"" 4)" = "S1__count|count/S1|report" ] && [ "$(completions "kanit plan --su" 2)" = "--summary" ] && [ "$(completions "kanit control \"\"" 2)" = "stop|retry|cancel" ] && [ "$(completions "kanit report --launch \"\"" 3)" = "$(basename "$(last_launch)")" ] && [ "$(completions "kanit run \"my\\ flow.toml\" -t \"\"" 4)" = "S1__count|count/S1|report" ] && [ "$(completions "kanit run zz" 2)" = "zz b.txt" ] && [ "$(completions "kanit prepare --pa" 2)" = "--params" ]'
"$kanit" help run > help-run.txt
rc1=$?
"$kanit" run --help > run-help.txt
rc2=$?
"$kanit" schema > schema.json
check "help shows a command's options, also through --help, and schema prints JSON" '[ $rc1 = 0 ] && [ $rc2 = 0 ] && cmp -s help-run.txt run-help.txt && grep -q "^  --max-threads N" help-run.txt && jq -e ".properties.rules.items.additionalProperties == false" schema.json > /dev/null'
"$kanit" status --launch 20000101T000000.000-00000000 2> noid.txt
rc=$?
check "status --launch names a launch that does not exist" '[ $rc = 1 ] && grep -q "no launch 20000101T000000.000-00000000" noid.txt'
"$kanit" plan workflow.toml -t S1__cuont 2> typo-target.txt
rc=$?
check "an unknown target names the rule probably meant" '[ $rc = 2 ] && grep -q "unknown target .S1__cuont.; did you mean .S1__count.?" typo-target.txt'

new hints
mkdir -p "from here/data flow" work && cd "from here"
{ header hints; rule S1__a '[]' '["a.txt"]' '"echo why >&2; exit 3"'; } > "data flow/my flow.toml"
"$kanit" run "data flow/my flow.toml" "${iso[@]}" -d ../work > hints.txt 2> hints.err
typed() { sed -n "s/^ .*  \(kanit $1 .*[^ ]\)   .*/\1/p" hints.txt | sed "s|^kanit|$kanit|"; }
eval "$(typed logs)" > typed-logs.txt; rc1=$?
eval "$(typed run) -q --json ${iso[*]}" > typed-run.json 2> /dev/null; rc2=$?
check "the commands a failed launch suggests work as typed from another directory, and run in the same working directory" '[ $rc1 = 0 ] && grep -q "^why$" typed-logs.txt && grep -q "kanit logs -d $(realpath ../work) a/S1" hints.err && [ $rc2 = 1 ] && [ "$(status_of typed-run.json failed)" = 1 ] && [ "$(ls ../work/.kanit/launches | wc -l)" = 2 ] && [ ! -e "data flow/.kanit" ]'
cd ..
"$kanit" init --template my.toml > next-init.txt && "$kanit" prepare my.toml -o other.toml > next-prepare.txt
"$kanit" validate "from here/data flow/my flow.toml" > one.txt
check "init and prepare name their file in the commands to type next, and validate counts one rule as one" 'grep -q "^valid: hints (1 rule, 1 selected, 0 groups, 0 shared)$" one.txt && grep -q "then: kanit prepare my.toml$" next-init.txt && grep -q "Next: kanit graph other.toml --by step, then kanit plan other.toml$" next-prepare.txt'

new empty
"$kanit" report -d . 2> nolaunch.txt
rc1=$?
"$kanit" logs -d . a/S1 2> nosample.txt
"$kanit" logs -d . x 2> noattempt.txt
rc2=$?
"$kanit" status --history x 2> hist-x.txt
rc3=$?
check "commands with nothing recorded exit 1, and --history x says it takes a number" '[ $rc1 = 1 ] && [ $rc2 = 1 ] && grep -q "no launch recorded" nolaunch.txt && grep -q "no launch recorded" nosample.txt && [ $rc3 = 2 ] && grep -q "history takes a whole number of launches, and no workflow file x exists" hist-x.txt'
mkdir cl && cd cl && touch afile
{ header cl; rule a '[]' '["a.txt"]' '"touch a.txt"'; rule b '["a.txt"]' '["b.txt"]' '"touch b.txt"'; } > wf.toml
"$kanit" plan .. 2> dir-wf.txt; r1=$?
"$kanit" plan wf.toml -d afile 2> file-d.txt; r2=$?
"$kanit" verify wf.toml > verify.txt; r3=$?
check "a directory as WORKFLOW and -d naming a file are refused, and verify without records leaves no .kanit behind" '[ $r1 = 2 ] && grep -q "is a directory; name the workflow file in it" dir-wf.txt && [ $r2 = 2 ] && grep -q "names a file, not a directory" file-d.txt && [ $r3 = 1 ] && grep -qE "^unrecorded +a$" verify.txt && [ ! -e .kanit ]'
cd ..
printf '[workflow]\nname = "f"\nversion = "1"\n\n[[rules]]\nname = "x"\noutptu = ["x.txt"]\nshell = "true"\nmemory = "1M"\n' > typo.toml
{ echo "written before"; "$kanit" validate typo.toml; "$kanit" version; } > shared.txt 2>&1
check "a workflow error shows the offending line, and output to a file other commands also write appends to it" '[ "$(head -1 shared.txt)" = "written before" ] && grep -q "unknown key .outptu." shared.txt && grep -q "^  7 | outptu" shared.txt && tail -1 shared.txt | grep -q "^kanit "'
fi

# --- Monitoring ---

if want monitoring; then
new watch
{ header watch; rule w '[]' '["w.txt"]' '"echo working >&2; sleep 3; touch w.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json &
runner=$!
wait_until 50 'grep -qs working .kanit/launches/*/attempts/w/001/stderr.log'
"$kanit" watch -d . --once > view.txt
"$kanit" status -d . --json > running.json
"$kanit" control -d . stop nosuch 2> ctl.txt
ctl_rc=$?
wait $runner
check "status --json describes a running launch, and control refuses a rule it does not run" 'jq -e ".v == 1 and .status == \"running\" and .counts.running == 1 and (.counts | has(\"not_started\")) and .finished == null and .failures == [] and .changed_outputs == [] and .engine_key == 4 and (.engine | startswith(\"kanit \"))" running.json > /dev/null && [ $ctl_rc = 1 ] && grep -q "rule nosuch is not part of the running launch" ctl.txt'
check "watch --once shows the running rule with its memory and last output, in the run log's columns" 'grep -qE "^  RUN +w " view.txt && grep -q working view.txt && grep -qE "[0-9] [KMG]iB / +64 MiB" view.txt && grep -qE "^  STATUS  STEP" view.txt'

new wait
{ header wait
  rule w '[]' '["w.txt"]' '"echo working >&2; until [ -e go ]; do sleep 0.05; done; touch w.txt; exit $(cat go)"'
  rule after '["w.txt"]' '["after.txt"]' '"touch after.txt"'
} > wf.toml
"$kanit" wait -d . 2> none.txt
echo "none $?" > codes.txt
n=0
for how in ok fail interrupt stop kill; do
  rm -f go
  n=$((n + 1))
  "$kanit" run wf.toml --no-isolation --rerun -q > "run-$how.txt" 2> /dev/null &
  runner=$!
  wait_until 100 '[ "$(ls .kanit/launches 2> /dev/null | wc -l)" = $n ] && grep -qs working "$(last_launch)/attempts/w/001/stderr.log"'
  "$kanit" wait -d . --timeout 0 > /dev/null 2> "look-$how.txt"
  look=$?
  "$kanit" wait -d . > "wait-$how.txt" 2> "wait-$how.err" &
  waiter=$!
  case $how in
    ok) echo 0 > go ;;
    fail) echo 3 > go ;;
    interrupt) kill -TERM $runner ;;
    stop) "$kanit" control -d . stop w > /dev/null ;;
    kill) kill -KILL $runner ;;
  esac
  wait $runner 2> /dev/null
  rc=$?
  wait $waiter
  echo "$how $look $rc $?" >> codes.txt
done
"$kanit" run wf.toml --no-isolation --max-memory 1M -q > /dev/null 2>&1
rc=$?
"$kanit" wait -d . > /dev/null
echo "refused $rc $?" >> codes.txt
"$kanit" wait -d . --launch "$(ls .kanit/launches | head -1)" --json > first.json
echo "first $?" >> codes.txt
check "wait exits as the run did, with 124 when its time runs out and 1 for a killed engine" '[ "$(tr "\n" "," < codes.txt)" = "none 1,ok 124 0 0,fail 124 1 1,interrupt 124 130 130,stop 124 1 1,kill 124 137 1,refused 2 2,first 0," ] && grep -q "no launch recorded in" none.txt && grep -q "is still running$" look-ok.txt && jq -e ".status == \"completed\" and .exit_status == 0" first.json > /dev/null'
check "wait says nothing until the launch ends, then prints the lines run printed" '[ ! -s wait-fail.err ] && [ "$(tail -n +2 wait-fail.txt)" = "$(cat run-fail.txt)" ] && [ "$(tail -n +2 wait-ok.txt)" = "$(cat run-ok.txt)" ] && grep -qE "^ +unfinished " wait-kill.txt'
"$kanit" status -d . > status.txt
"$kanit" status -d . --json > status.json
"$kanit" watch -d . --once > view.txt 2> view.err
check "after a refused launch, status shows it and the last one that ran, watch shows that one, and --json keeps to the newest" '[ "$(grep -cE "^ +launch +wait " status.txt)" = 2 ] && grep -qE "^ +refused +rule w needs " status.txt && grep -qE "^ +unfinished " status.txt && jq -e ".status == \"refused\" and .exit_status == 2" status.json > /dev/null && grep -q "was refused; this is .*, the last one that ran" view.err && grep -q unfinished view.txt'

new logs-command
{ header logs
  rule talk '[]' '["t.txt"]' '"echo to-out; echo to-err >&2; touch t.txt"'
  rule flaky '[]' '["f.txt"]' '"if [ -f tried ]; then echo second; touch f.txt; else touch tried; echo first; exit 1; fi"' 'retries = 1'
  rule S1__speak '[]' '["p.txt"]' '"echo spoken; touch p.txt"'
  rule broke '[]' '["b.txt"]' '"echo why-it-broke >&2; exit 3"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q -k > /dev/null 2>&1
"$kanit" logs -d . speak/S1 --stdout > pair.txt
"$kanit" logs p.txt --stdout > path.txt
"$kanit" explain wf.toml p.txt > path-explain.txt
"$kanit" logs speak_S1 2> typo.txt
"$kanit" explain wf.toml nothing.txt 2>> typo.txt
check "logs and explain take a file for the rule that writes it, and a near miss names the rule probably meant" 'cmp -s path.txt pair.txt && [ -s path.txt ] && grep -q "^speak/S1 (rule S1__speak): is reused" path-explain.txt && grep -q "unknown rule .speak_S1.; did you mean .speak/S1.?" typo.txt && grep -q "unknown rule .nothing.txt." typo.txt'
"$kanit" logs -d . talk > both.txt
"$kanit" logs -d . -n 1 > failed.txt
"$kanit" logs wf.toml talk --stderr > err.txt
"$kanit" logs -d . flaky --attempt 1 --stdout > first.txt
"$kanit" logs -d . flaky --stdout > last.txt
check "logs shows a rule's streams under their headers, one stream, an earlier attempt, a rule named by STEP/SAMPLE, or the newest launch's failures" 'grep -qE "^stdout  talk  attempt 1  completed  7 B$" both.txt && grep -q "^to-out$" both.txt && grep -q "^to-err$" both.txt && [ "$(cat err.txt)" = to-err ] && [ "$(cat first.txt)" = first ] && [ "$(cat last.txt)" = second ] && [ "$(cat pair.txt)" = spoken ] && grep -qE "^stderr  broke  attempt 1  failed, exit 3  13 B$" failed.txt && grep -q "^why-it-broke$" failed.txt && ! grep -q talk failed.txt'
{ header logs; rule slow '[]' '["s.txt"]' '"for i in 1 2 3; do echo tick-$i; sleep 0.4; done; touch s.txt"'; } > slow.toml
"$kanit" run slow.toml "${iso[@]}" -q > /dev/null &
runner=$!
wait_until 50 '[ -n "$(ls -d .kanit/launches/*/attempts/slow/001 2> /dev/null)" ]'
timeout 10 "$kanit" logs -d . slow --stdout --follow > follow.txt
rc=$?
wait $runner
check "logs --follow streams a running attempt and returns when it ends" '[ $rc = 0 ] && [ "$(grep -c tick- follow.txt)" = 3 ]'

new control
{ header control
  rule slow '[]' '["s.txt"]' '"sleep 30; touch s.txt"'
  rule after '["s.txt"]' '["a.txt"]' '"touch a.txt"'
  rule bad '[]' '["b.txt"]' '"[ -f fixed ] && touch b.txt"'
  rule b2 '["b.txt"]' '["b2.txt"]' '"touch b2.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k --grace 1 -q --json > s.json 2> /dev/null &
runner=$!
wait_until 50 'jq -e "select(.event == \"task_failed\" or (.event == \"task_finished\" and .status == \"failed\"))" .kanit/launches/*/events.jsonl > /dev/null 2>&1'
touch fixed
"$kanit" control -d . retry bad > /dev/null
wait_until 50 '[ -f b2.txt ]'
"$kanit" control -d . stop slow > /dev/null
wait $runner
"$kanit" control -d . cancel 2> ended.txt
rc=$?
check "control retries a failed rule with its blocked consumers, stops a rule on request, and refuses an ended launch" '[ -f b2.txt ] && [ "$(status_of s.json completed)" = 2 ] && [ "$(status_of s.json cancelled)" = 1 ] && [ "$(status_of s.json blocked)" = 1 ] && jq -e ".status == \"stopped\" and ([.failures[] | select(.status == \"cancelled\") | .reason] == [\"stopped on request\"])" s.json > /dev/null && [ "$(jq -r "select(.event == \"control\") | .result" "$(last_launch)/events.jsonl" | tr "\n" " ")" = "retrying stopping " ] && [ $rc != 0 ] && grep -q "has ended" ended.txt'

new clean
{ header clean
  rule a '[]' '["a.txt"]' '"date +%s%N > a.txt"'
  rule b '[]' '["b.txt"]' '"touch b.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q > /dev/null
for _ in 1 2 3; do "$kanit" run wf.toml "${iso[@]}" -t a --rerun -q > /dev/null; done
first=$(ls .kanit/launches | head -1)
"$kanit" clean -d . --keep 1 --dry-run > dry.txt
kept_dry=$(ls .kanit/launches | wc -l)
"$kanit" clean -d . --keep 1 > clean.txt
check "clean --dry-run removes nothing; clean --keep keeps the newest launches and one that holds a recorded attempt" '[ "$kept_dry" = 4 ] && grep -q "would remove 0 containers and 2 launches" dry.txt && [ "$(ls .kanit/launches | wc -l)" = 2 ] && [ -d ".kanit/launches/$first" ] && grep -q "kept 1 older launch" clean.txt'

new run-milestones
{ header run-milestones
  rule S1__trim '[]' '["t1"]' '"touch t1"'
  rule S2__trim '[]' '["t2"]' '"touch t2"'
  rule S1__align '["t1"]' '["a1"]' '"touch a1"'
  rule S2__align '["t2"]' '["a2"]' '"echo index missing >&2; exit 5"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k --json > s.json 2> err.txt
check "the run log names rules by step and sample in rows of the table, and every line is a row or a failure's detail" 'grep -qE "plan +4 rules: 2 steps for 2 samples$" err.txt && grep -qE "^[0-9:]{8} +[0-9]+/4  DONE +trim +S1 " err.txt && grep -qE "FAIL +align +S2 .*  exit 5$" err.txt && grep -qE "^ +[|│] index missing$" err.txt && grep -qE "kanit logs align/S2" err.txt && ! sed -n "/^TIME /,\$p" err.txt | grep -vqE "^(TIME |[0-9:]{8} +[0-9]+/4  (START|DONE|FAIL|INFO|WARN) |  +([|│] |kanit logs ))"'

new run-lines
{ header run-lines
  rule ok '[]' '["ok.txt"]' '"touch ok.txt"'
  rule bad '[]' '["bad.txt"]' '"exit 4"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -k --json > s.json 2> err.txt
first_log="$(last_launch)/launch.log"
"$kanit" run wf.toml "${iso[@]}" -k --json > s2.json 2> err2.txt
check "run opens with its launch, plan, budget and records, and launch.log under .kanit/latest keeps the same lines and the summary" '[ "$(sed -n 1p err.txt | cut -d" " -f1)" = kanit ] && grep -qE "^ +plan +2 rules$" err.txt && grep -qE "^ +budget +4 threads, 2.0 GiB, 4 jobs, (isolated|no isolation)$" err.txt && grep -qE "^ +records +\.kanit/latest/ +log launch.log +page report.html$" err.txt && grep -qE "^[0-9]{2}:[0-9]{2}:[0-9]{2} +[0-9]+/2  FAIL +bad .*  exit 4$" err.txt && head -n "$(wc -l < err.txt)" "$first_log" | cmp -s - err.txt && grep -qE "^ +failed +1 of 2 rules done in [^:]*: 1 failed$" "$first_log" && [ "$(readlink .kanit/latest)" = "launches/$(basename "$(last_launch)")" ] && head -n "$(wc -l < err2.txt)" .kanit/latest/launch.log | cmp -s - err2.txt && [ -s "$(last_launch)/report.html" ]'
"$kanit" run wf.toml "${iso[@]}" -k -q > text.txt 2> /dev/null
"$kanit" status -d . > status.txt
"$kanit" status -d . --json > status.json
"$kanit" plan wf.toml --json > plan.json
"$kanit" status -d . --history 2 --json > history.json
check "run and status print text wherever their output goes, and JSON only with --json" 'grep -qE "^ +failed +1 of 2 rules done in " text.txt && ! grep -q "{" text.txt && grep -qE "^ +failed +1 of 2 rules done in " status.txt && ! grep -q "{" status.txt && jq -e ".status == \"failed\"" status.json > /dev/null && jq -e ".rules | length == 2" plan.json > /dev/null && jq -e "length == 2 and .[0].failed == 1" history.json > /dev/null'
sed -i 's/"v": *1,/"v": 99,/' .kanit/latest/attempts/bad/001/record.json
"$kanit" report -d . > newer.tsv 2> newer.txt
rc=$?
check "report leaves out a record that a newer kanit wrote, and names it" '[ $rc = 1 ] && grep -q "/bad/001/record.json is not valid JSON or comes from a newer kanit" newer.txt && [ "$(wc -l < newer.tsv)" = 1 ]'
fi

# --- Terminal ---

if want terminal; then
if command -v tmux > /dev/null; then
tm() { tmux -L "kanit-check-$$" -f /dev/null "$@"; }
start() { for _ in $(seq 30); do tm new-session -d "$@" 2> /dev/null && return 0; sleep 0.1; done; tm new-session -d "$@"; }
screen() { tm capture-pane -p -t "$sess"; }
wait_for() { local pattern=$1; wait_until 50 'screen | grep -q -- "$pattern"'; }

new watch-tty
{ header watch-tty
  rule slow '[]' '["s.txt"]' '"echo to-stdout; echo to-stderr >&2; sleep 4; touch s.txt"'
  rule quick '[]' '["q.txt"]' '"touch q.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json &
runner=$!
wait_until 50 '[ -d .kanit/launches ]'
sess=w1; start -s "$sess" -x 100 -y 14 "NO_COLOR=1 \"$kanit\" watch -d . --interval 200; echo \$? > exit.txt; stty -a > stty.txt"
check "the interactive view lists the running rule first with its last output and the reservations" 'wait_for "RUN  *slow .*to-stderr" && screen | grep -q "1 of 4 reserved" && screen | grep -q "64 MiB of 2.0 GiB reserved"'
tm send-keys -t "$sess" Enter
check "enter follows the selected attempt's standard error, and o switches to standard output" 'wait_for "slow .*attempt 1  *RUN  *stderr" && screen | grep -q "^to-stderr" && tm send-keys -t "$sess" o && wait_for "^to-stdout"'
tm send-keys -t "$sess" q t
check "t shows the timeline" 'wait_for "slow  *>>>"'
wait $runner
check "the view follows the launch to its end and stays open" 'wait_for "completed" && wait_for "slow  *===="'
tm send-keys -t "$sess" q q
wait_until 50 '[ -s stty.txt ]'
check "q leaves the view with status 0 and the terminal restored" '[ "$(cat exit.txt)" = 0 ] && grep -q " icanon" stty.txt && grep -q " echo " stty.txt'
rm -f exit.txt stty.txt
sess=w2; start -s "$sess" -x 100 -y 14 "NO_COLOR=1 \"$kanit\" watch -d . --interval 200; echo \$? > exit.txt; stty -a > stty.txt"
wait_for "kanit .*launch" && tm send-keys -t "$sess" C-c
wait_until 50 '[ -s stty.txt ]'
c_rc=$(cat exit.txt); grep -q " icanon" stty.txt && c_tty=1 || c_tty=0
rm -f exit.txt stty.txt
sess=w3; start -s "$sess" -x 100 -y 14 "NO_COLOR=1 \"$kanit\" watch -d . --interval 200; echo \$? > exit.txt; stty -a > stty.txt"
wait_for "kanit .*launch"
kill -TERM "$(pgrep -P "$(tm display-message -p -t "$sess" '#{pane_pid}')" -x kanit)"
wait_until 50 '[ -s stty.txt ]'
check "an interrupt key and SIGTERM leave the view with the terminal restored" '[ "$c_rc" = 0 ] && [ $c_tty = 1 ] && [ "$(cat exit.txt)" = 0 ] && grep -q " icanon" stty.txt'

new watch-control
{ header watch-control
  rule long '[]' '["l.txt"]' '"echo long-runs >&2; sleep 30; touch l.txt"'
  rule after '["l.txt"]' '["a.txt"]' '"touch a.txt"'
  rule other '[]' '["o.txt"]' '"touch o.txt"'
} > wf.toml
"$kanit" run wf.toml "${iso[@]}" --grace 1 -q --json > s.json 2> /dev/null &
runner=$!
wait_until 50 '[ -d .kanit/launches ]'
sess=w4; start -s "$sess" -x 120 -y 16 "NO_COLOR=1 \"$kanit\" watch -d . --interval 200; echo \$? > exit.txt"
check "the view lists a rule that has yet to start as waiting for its producer" 'wait_for "WAIT  *after .*after long"'
tm send-keys -t "$sess" / l o n g Enter
check "/ keeps the rules whose name matches" 'wait_for "RUN  *long" && ! screen | grep -q "WAIT  *after"'
tm send-keys -t "$sess" i
check "i shows the selected rule's request and live counters" 'wait_for "request  *1 thread, 64 MiB" && screen | grep -q "^  memory  "'
tm send-keys -t "$sess" S
wait $runner
check "S stops the selected running rule through the control file" 'jq -e "select(.event == \"control\" and .command == \"stop\" and .rule == \"long\")" "$(last_launch)/events.jsonl" > /dev/null && [ "$(status_of s.json cancelled)" = 1 ]'
tm send-keys -t "$sess" q q

new watch-dead
{ header watch-dead; rule long '[]' '["l.txt"]' '"sleep 30; touch l.txt"'; } > wf.toml
"$kanit" run wf.toml "${iso[@]}" -q --json > s.json 2> /dev/null &
runner=$!
wait_until 50 'grep -qs task_started .kanit/launches/*/events.jsonl'
kill -KILL $runner
wait $runner 2> /dev/null
sess=w5; start -s "$sess" -x 120 -y 12 "NO_COLOR=1 \"$kanit\" watch -d . --interval 200"
check "the interactive view of a killed launch says it did not finish and shows nothing running" 'wait_for "unfinished" && ! screen | grep -q "running"'
tm send-keys -t "$sess" S
check "the view sends no command to a launch without its engine" 'wait_for "the launch has ended" && [ ! -s "$(last_launch)/control" ]'
tm send-keys -t "$sess" q q

new run-tty
{ header run-tty
  rule ok '[]' '["ok.txt"]' '"touch ok.txt"'
  rule bad '[]' '["bad.txt"]' '"echo first-error-line >&2; echo last-error-line >&2; exit 3"'
  rule after '["bad.txt"]' '["after.txt"]' '"touch after.txt"'
} > wf.toml
sess=r1; start -s "$sess" -x 120 -y 20 "NO_COLOR=1 \"$kanit\" run wf.toml ${iso[*]} -k; echo \$? > exit.txt; sleep 30"
wait_until 100 '[ -s exit.txt ]'
check "on a terminal run prints a failure's last error lines, the blocked rules, no footer and a readable summary" '[ "$(cat exit.txt)" = 1 ] && screen | grep -qE "FAIL +bad .*  exit 3$" && screen | grep -qE "^ +[|│] last-error-line" && screen | grep -qE "blocked +after +after bad failed" && ! screen | grep -qE " of 3 rules   " && screen | grep -qE "^ +failed +1 of 3 rules done in [^:]*: 1 failed, 1 blocked$" && screen | grep -qE "^ +next +kanit logs bad " && ! screen | grep -q "{"'
rm -f exit.txt
sess=r3; start -s "$sess" -x 400 -y 20 "\"$kanit\" run wf.toml ${iso[*]} -k --json --no-color; echo \$? > exit.txt; sleep 30"
wait_until 100 '[ -s exit.txt ]'
esc=$(printf '\033')
check "run --json --no-color prints the JSON summary without colors on a terminal" '[ "$(cat exit.txt)" = 1 ] && screen | grep -q "\"status\":\"failed\"" && ! tm capture-pane -e -p -t "$sess" | grep -qF "$esc"'

new run-footer
{ header run-footer
  rule S1__trim '[]' '["t1"]' '"touch t1"'
  rule S2__trim '[]' '["t2"]' '"touch t2"'
  rule S1__align '["t1"]' '["a1"]' '"touch a1"'
  rule S2__align '["t2"]' '["a2"]' '"sleep 4; touch a2"'
} > wf.toml
sess=r4; start -s "$sess" -x 120 -y 20 "NO_COLOR=1 \"$kanit\" run wf.toml ${iso[*]}; echo \$? > exit.txt; sleep 30"
wait_until 60 'screen | grep -qE "^ +3 of 4 rules   1 running"'
check "on a terminal the footer is a table of the steps with their counts, then the counts and the running rule" 'screen | grep -qE "^ +trim +[#━]+ +2/2  [+✓]$" && screen | grep -qE "^ +align +[#━]+[-─]+ +1/2  1 running$" && screen | grep -qE "^ +3 of 4 rules   1 running   .*align/S2 "'
wait_until 100 '[ -s exit.txt ]'

tm kill-server 2> /dev/null
rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/kanit-check-$$"
else skip "interactive watch (needs tmux)"; fi
fi

# --- Summary ---

echo
echo "$pass passed, $failed failed, $skipped skipped"
[ $failed = 0 ] || exit 1
[ $skipped = 0 ] || exit 3
