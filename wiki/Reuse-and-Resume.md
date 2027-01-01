kanit compares recorded rule keys and output identities to decide what to reuse. This page explains those checks, what happens to outputs edited by hand, and how to force a rule to run. Dependencies that the workflow does not declare cannot participate in the check.

## Plan, explain, run

`kanit plan` prints the decision for every step, and with `--rules` for every rule; `kanit explain` shows one rule's key part by part, and takes a file the rule writes as well as its name; `kanit run` acts on the same decisions. A rule is reused only for one reason, `unchanged`. It runs for any of these:

- `no completed record`: the rule has no retained successful record, for example because it never completed or the dispatch journal marks it unfinished after a crash. A failed rerun can retain an earlier successful record and restore its outputs.
- `last attempt failed: REASON`: the same, and the rule failed in the newest launch that ran anything.
- `producer NAME runs`: a rule it depends on runs first, so its inputs are about to change. With `; reused if its outputs repeat`, the producer sets `cutoff = true`, and this rule may still be reused once the producer has run ([Cutoff](#cutoff)).
- `inputs changed`, `command changed`, `resource request changed`, `declared outputs, log or benchmark changed`, `a producing rule changed`, `engine key changed`: the first part of the [rule key](#the-rule-key) that differs from the record.
- `environment changed: NAME, ...`: the keyed environment variables whose values differ.
- `PATH finds another NAME`, `PATH no longer finds NAME`, `PATH now finds NAME`: a program that the command names is not where it was, with `named in SCRIPT` when only a script of the command names it ([PATH](#path)).
- `input missing: PATH`: an external input does not exist. `run` refuses to start until it does.
- `output missing: PATH`: a recorded output was deleted.
- `output changed: PATH (run refuses without --rerun-rule or --rerun)`: a recorded output was changed outside kanit ([Changed outputs](#changed-outputs)).
- `rerun requested`: `--rerun` or `--rerun-rule` names the rule.

## The rule key

When a rule completes, kanit records its key, made of seven parts:

1. **Command**: the `shell` text, with the rule's `workdir` and `links`, and for container rules the image ID, mounts and joined service.
2. **Environment**: the values of `LANG`, `LC_ALL` and `TZ`, and of every name given with `--pass-env`, and the programs that [`PATH`](#path) finds.
3. **Request**: threads, memory, resource groups and shared inputs, as written.
4. **Writes**: the declared outputs, log and benchmark paths, as written.
5. **Inputs**: the identity of every input file, or its content digest where one is stored, under its path relative to the working directory when inside it ([Moving a project](#moving-a-project)). The order of the `input` list counts too, so a reordered list runs the rule again.
6. **Producers**: the key of every rule that produces one of the inputs.
7. **Engine key**: a number raised only when a change to kanit can change what a rule produces.

A rule is reused when its key is the same as the recorded one and every recorded output still has the identity kanit recorded. `explain` names the parts that differ:

Here `LANG` differs from the launch that recorded the rule (paths shortened):

```text
rule gc_s1: runs (environment changed: LANG)
  recorded: 2026-11-07T06:10:54.961Z, attempt .../attempts/gc_s1/001
  command    same
  environment changed
  request    same
  writes     same
  inputs     same
  producers  same
  engine key same
    LANG: was 'en_US.UTF-8', now 'C.UTF-8'
```

For a list between colons, it names the entries added or removed, or says `same entries in another order`. For the inputs, it lists each file that was added, removed or changed, or says `inputs in another order`.

No other variable is part of the key. Host rules also receive `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS` and `TERM`, but a change to one of them reruns nothing; name a variable with `--pass-env` to pass it and key it. Everything else stays out of rules ([Running workflows](Running-Workflows.md#what-a-command-sees)).

The engine key is 4. Rebuilding kanit reruns nothing: the executable's own digest is recorded in each launch, not in rule keys. Upgrading reruns rules only when the new version changes the engine key or what it records about inputs, and its changelog says so first, among the changes that need action.

### PATH

`PATH` counts for the programs it finds, so its text may change as long as a rule still gets the same ones:

- A repeated entry, a folder that does not exist, or another order changes nothing by itself.
- When a program is found in another folder, is gone or is new, the rules whose command names it run, and so do the rules whose command names a script that does. `plan` says `PATH finds another samtools`, and `explain` shows both places:

  ```text
      PATH: added /opt/samtools-1.21/bin
      samtools is /opt/samtools-1.21/bin/samtools, was /usr/local/bin/samtools
  ```

- A script is a file that starts with `#!` or ends in `.sh`, `.bash`, `.py`, `.R`, `.r`, `.pl`, `.awk`, `.rb`, `.jl` or `.lua`. The command names it by a path, or as a program such as `zcat`, which calls `gzip`.
- When no command or script of the reused rules names a program that moved or is gone, `plan` and `run` only note it. Look at that note when a script calls other scripts, because kanit does not read those.
- A container rule gets the `PATH` of its image, so yours does not count for it unless you hand it over with `--pass-env PATH`.

A program is the same only in the same folder: the `python3` of a virtual environment is a link to the system's, but finds other packages. What happens inside a folder that stays on `PATH` is not noticed: a program updated, replaced or deleted there reruns nothing. Declare it as an input if its version matters. An entry that is empty or relative, or a folder that cannot be listed, leaves kanit unable to compare. Then any other difference in `PATH` runs every host rule again.

## File identity

A file's identity is its inode, size, and modification and change times, which kanit reads with `statx`. An ordinary rewrite changes the change time even if it restores the modification time. This detects such edits without reading the contents, but cannot detect changed bytes when all recorded fields remain equal, for example a same-size rewrite within one filesystem timestamp tick. `verify --content` reads recorded outputs and compares stored digests; without an earlier digest, it records one rather than proving that the bytes never changed. The device number is left out because btrfs device numbers can change after remounting.

A directory's identity covers every entry below it: each file's identity, and each directory by name, so an empty directory counts. Adding, removing, renaming or editing any of them changes it. A dangling symlink counts as missing, so the identity changes when its target appears. A symlink to a directory below a directory input is refused, with its path: its target's contents would go unseen. Declare the directory it names as an input of its own. `.kanit/` directories are left out, since kanit writes into them while rules run.

## Moving a project

Paths inside the working directory enter rule keys and `state.json` relative to it. Moving the whole directory with `.kanit/` on the same filesystem can preserve reuse when file identities and the other key parts stay unchanged. Check the resulting plan:

```sh
mv ~/runs/rnaseq ~/projects/rnaseq-2026
kanit plan ~/projects/rnaseq-2026/workflow.toml
```

- An absolute path inside the project still names the old place. A `shell` that holds one has to be edited, and its rule then runs; programs that a `PATH` entry under the project finds are in another folder now; an input written through a symlinked spelling of the project's directory gets another key. Write paths inside the project relative to it.
- A copy is not a move: `cp`, `rsync` or a move to another file system give every file a new identity. `kanit verify --copied` makes up for that ([Copied folders](#copied-folders)).
- A shared service's `command` names absolute paths, since it runs in `/tmp`; after a move it must be rewritten, and the rules that join it run again.
- Containers that a killed launch left behind carry the old path, so `kanit clean` in the new place does not find them; remove them with `podman rm`.

### Copied folders

After `cp -a`, `rsync -a`, an archive, or a move to another disk, every file has another inode and change time, and kanit would run everything again. `plan` and `run` say so when the files look like copies. Tell kanit that the folder is one:

```sh
cp -a ~/runs/rnaseq /archive/rnaseq
kanit verify /archive/rnaseq/workflow.toml --copied
```

```text
2547 files are taken for the recorded ones, by size and modification time, 7 by content
2543 outputs checked: all match
```

- A file counts as the recorded one when it has its size and modification time. Where kanit knows a digest of it, from `cutoff`, `verify --content` or an input manifest, the bytes decide instead.
- A folder that a rule reads counts when nothing in it is newer than the rule's results.
- This goes for every file the records name, also outside the run folder. What does not match is left as it is, and its rules run again.
- Equal size and time do not prove equal bytes, so kanit never does this by itself. For proof, run `kanit verify --content` before you copy: it stores a digest of every output.
- A copy that loses the times, as plain `cp -r` makes, is only recognized by digests.

To use a copied folder as the source of [`--from`](#results-from-another-run-folder), add `--copied` there: `kanit run --from /archive/rnaseq --copied`. That only reads the folder, so it can be write-protected.

## Content digests

Some files are keyed on a SHA-256 digest of their bytes instead of their identity. Their identity then only tells kanit when to hash them again, so a file that is touched, copied back or rewritten with the same bytes keeps its consumers reused. Consumers are keyed on digests for two kinds of files: the outputs of cutoff rules and the inputs listed in an input manifest. ([`verify --content`](#verify-outputs) also stores digests of recorded outputs, which lets a launch accept an output whose identity changed but whose bytes did not.)

### Cutoff

`cutoff = true` on a rule hashes its outputs after it succeeds. Each consumer is keyed on the digests of the outputs it reads instead of the producer's key, so when the rule runs again and writes the same bytes, its consumers are reused, and when one output changes, only the rules that read it run. Here `sort_calls` sorts a table of calls and has `cutoff = true`; the input is rewritten with the same lines in another order:

```sh
kanit plan workflow.toml
```

```text
RULE        DECISION  WHY
sort_calls  run       inputs changed
report      run       producer sort_calls runs; reused if its outputs repeat
2 to run, 0 to reuse
```

```sh
kanit run workflow.toml --max-threads 2 --max-memory 1G
```

```text
kanit 0.9.5   cutoff   launch 20261108T121726.579-c84630ba
          plan         2 rules
          budget       2 threads, 1.0 GiB, 2 jobs, isolated
          records      .kanit/latest/   log launch.log   page report.html

TIME      RULES  STATUS  STEP           TOOK             MEMORY      CPU  NOTE
05:17:27    0/2  START   sort_calls                 - /  64 MiB    - / 1
05:17:27    1/2  DONE    sort_calls     3 ms        - /  64 MiB    - / 1
```

`sort_calls` wrote the same sorted file, so `report` was reused without running. Use it on rules whose outputs often repeat byte for byte when their inputs change, such as sorting, filtering or format conversion. A file that embeds the time or the run directory never repeats, so cutoff only costs a hash there.

### Input manifests

`kanit run --input-manifest FILE` checks external inputs against known digests before anything runs. The manifest is a JSON object from absolute paths to digests:

```json
{
  "/data/run42/s1_1.fq.gz": "sha256:8f5c315a0c047803538f09c2e8375f50b1f0e79c5f905b60bc63855ae07c4afc",
  "/data/run42/s1_2.fq.gz": {
    "sha256": "sha256:bb41814ab351dd154603d028cb6477e3551723e0b1250886504a7b56bef4282e",
    "stamp": {
      "dev": 64769, "ino": 1311, "size": 2048117,
      "mtime_ns": 1792985370282059424, "ctime_ns": 1792985370282059424
    }
  }
}
```

- A plain digest makes kanit hash the file once and remember the digest with the file's identity; later launches hash it again only if the identity changed.
- A digest with a `stamp` carries the identity the manifest's writer saw when it hashed the file. If the file's inode, size and modification and change times match the stamp, kanit trusts the digest without reading the file; `dev` may be present and is not compared, since it changes with every mount on btrfs. Use stamps only from a program you trust to write them.
- A file that is missing or does not match refuses the launch before any rule starts, with exit status 1.

Inputs listed in the manifest are keyed on their digests, like the outputs of cutoff rules.

## Changed outputs

If a recorded output was changed outside kanit, for example edited by hand, the next launch refuses to run rather than overwrite it (paths shortened):

```text
kanit: output of completed rule make changed since it was recorded: .../edit/out.txt
kanit: a recorded output changed outside kanit (.../edit/out.txt); to run the rule that wrote it again, keeping the earlier bytes in previous/, run with --rerun-rule make, or with --rerun for every rule
```

If a digest is stored for the output (a cutoff rule, or `verify --content`) and the bytes still match it, kanit records the new identity and the rule stays reused. Otherwise run the rule again on purpose with `--rerun-rule RULE`, or restore the file.

## Force a rule to run

- `--rerun-rule RULE` (repeatable) runs the named rules even when they are reusable. Their consumers follow, even when the new outputs are the same bytes; only a rule with `cutoff = true` leaves them reused then. Use it after fixing a tool the key cannot see, such as a binary updated in place.
- `--rerun` runs every selected rule.

Both work with `plan` and `explain` too, so you can see the effect first. Combine them with `--target RULE` to limit the launch to a rule and the rules it depends on.

## Results from another run folder

A new version of a pipeline usually gets a run folder of its own, and a new folder has no results. `--from` takes the ones an earlier folder already has:

```sh
kanit plan --from ../v1
kanit run --from ../v1
```

Here the script of one step changed between the two folders (`plan --rules`, path shortened):

```text
STEP    SAMPLE  DECISION  WHY
align   S1      take      unchanged
align   S2      take      unchanged
call    S1      run       scripts/call.sh, which its command names, differs here
call    S2      run       scripts/call.sh, which its command names, differs here
report          run       producer call/S1 runs
3 to run, 2 to take from .../v1, 0 to reuse
```

A result is taken when it would be reused if this workflow ran in the other folder: with the same key, and with outputs that are still as recorded there. A relative path, such as that of a sample sheet, can name one file there and another here; the two count as the same when their bytes are equal. After that the result belongs to this folder like one it made itself, and the other folder can go.

Behind a `cutoff` rule that has to run, a result may still hold. It comes along too, `plan` shows it as `run` with `reused if its outputs repeat`, and the launch reuses it if that rule writes the same bytes again ([Cutoff](#cutoff)).

A rule also runs, where the other folder alone would reuse it, for these reasons:

- `PATH differs here`: an input file or folder does not hold the same bytes in both places.
- `PATH exists here`: one of its outputs lies here already.
- `PATH, which its command names, differs here`: an [undeclared file](#undeclared-files) is not the same in both places.
- `FOLDER holds other files here`: it reads a folder that would not hold the same files.
- `producer NAME was made here`: it reads a result this folder made itself. So `--from` helps most in the first launch of a folder.

What moves, and what does not:

- Outputs, logs and benchmarks are copied. Where the file system can share data between files, as Btrfs and XFS can, a copy takes no space and almost no time. The other folder is only read.
- Undeclared files beside a taken output come along, such as the index a tool writes next to an alignment, because a later rule may need them. A file that lies here already stays as it is.
- An intermediate that `clean --intermediates` removed in the other folder counts as removed here.
- The record, command and output of each attempt are copied too, so `explain`, `logs` and `report --methods` describe a taken result.

Limits:

- The other folder's shell may have had another [`PATH`](#path). Its results are taken as long as it finds the same programs for their rules.
- A folder that was copied to another place has new file identities, so nothing is taken from it without `--copied` ([Copied folders](#copied-folders)). Renaming it changes nothing.
- A result that holds the path of its own folder, such as a list of files, still names the other folder.

## Undeclared files

A rule's key covers only what the rule declares. Here the command runs a script that the rule does not list in `input`:

```toml
[[rules]]
name = "count_s1"
input = ["reads/s1.txt"]
output = ["counts/s1.txt"]
shell = "bash scripts/count.sh reads/s1.txt > counts/s1.txt"
```

After the script is edited, the rule is still reused, and its output is still the old one. kanit cannot know what a command reads, but it can read the command, so it says what it sees there:

- `kanit validate` notes each step whose commands name existing files that their rules do not declare:

  ```text
  note: the commands of 2 rules of step count name scripts/count.sh, which they do not declare, so a change there reruns nothing; add it to input
  ```

- `kanit plan` and `kanit run` note the rules that are reused although such a file changed since they ran:

  ```text
  kanit: note: 2 rules of step count are reused, but undeclared paths their commands name changed since they ran, such as scripts/count.sh; add them to input, or run each again with --rerun-rule (kanit explain count/s1 lists them)
  ```

- `kanit explain` lists these files for one rule.

Adding the file to `input` settles it: the rule runs once, and again whenever the file changes.

- These are notes and change no decision, because a name is not always a read. A command that only writes a path into a report is noted too.
- A word of the command counts when it has a slash or a dot, holds nothing the shell expands, and names something that exists. The value of `--option=PATH` and each part of a list with commas count too.
- Left out are files in the folders of the rule's outputs and in its `workdir`, files the command redirects into, folders that hold a declared file, and system folders such as `/usr` and `/tmp`. For a container rule, so is what its container cannot see.
- A folder is compared by the files directly in it, not by those in its subfolders.
- A path built from a variable and a file that a script opens by itself stay unseen. `kanit run --check-reads` finds the ones in the working directory ([Checking declared inputs](Running-Workflows.md#checking-declared-inputs)).

`validate` also notes a command that names another rule's output without declaring it, when nothing makes it wait for that rule.

## Previous outputs

Before an attempt starts, kanit moves existing outputs into its `previous/` directory, named `<index>-<file name>`. If the command fails, is stopped or cannot start, it moves those files back and retains the earlier successful record when one exists, so neither the rule nor the rules that read its files run again because of the failure. A file that was changed outside kanit comes back as it was, and is still refused as a [changed output](#changed-outputs). Replacement files left by the failed attempt move to `failed/`. The next launch also tries to recover preserved files from interrupted attempts, but those attempts have no reusable completion record. A completed rerun's previous bytes remain under `.kanit/launches/<ID>/attempts/<rule>/<NNN>/previous/` until explicit cleanup ([Records](Records.md#cleaning-up)). Replacing large outputs repeatedly therefore grows the retained records.

Restoration depends on successful filesystem operations; it is not an atomic rollback across rules. After a crash, the journal invalidates an unfinished rule's success record even when its old files can be recovered, so it runs again. A separate end-of-launch check rejects completed results whose inputs changed during execution; that check invalidates reuse but does not automatically restore their previous outputs.

## Removed intermediates

`kanit clean --intermediates` removes the outputs a rule marks `intermediate`, such as alignments that later steps have read ([Records](Records.md#cleaning-up)). The state keeps the identity each had, so `plan` counts its rule and the rules that read it as done while the file is gone, and `verify` lists it as `removed`. When a rule that reads a removed file has to run, the rule that writes the file runs first, with the reason `removed output needed: PATH`, and the rules after it follow as for any producer that runs.

## Verify outputs

`kanit verify WORKFLOW` checks that every recorded output still has its recorded identity, and `--content` also compares the bytes with stored digests, storing a digest for every output that has none:

```text
4 outputs checked: all match
4 outputs checked by content, 4 digests stored: all match
```

Differences are listed as `missing`, `changed`, `content` or `unrecorded`, for an output whose identity was never recorded, and the exit status is 1. A [removed intermediate](#removed-intermediates) is listed as `removed` and is no difference. Stored digests let a later launch accept an output whose identity changed but whose bytes did not.

## Resume after a crash

Run the same command again. kanit writes a dispatch journal entry before moving old outputs and marks the attempt done after its result is on disk: appended to `.kanit/state.log`, which is synced at most once a second, and folded into `state.json` when the launch ends ([Records](Records.md#statelog)). An attempt without a durable completion can rerun even if its command finished. Saved results are reused only when their keys and outputs still match. Task cleanup depends on the run's isolation and keeper processes; see [Isolation](Running-Workflows.md#isolation) for the limits.
