Every `kanit` command and option. `kanit help COMMAND` shows the same for one command, and `kanit completion bash` completes commands, options and rule names in bash.

```text
kanit <command> [options]
```

## Common options

| Option              | Argument | Meaning                                          |
| ------------------- | -------- | ------------------------------------------------ |
| `-d`, `--workdir`   | DIR      | working directory, instead of the workflow's     |
| `-t`, `--target`    | RULE     | select RULE and its dependencies; repeatable     |

WORKFLOW defaults to `workflow.toml` in the current directory, the file `kanit init` writes. The working directory is the directory of the workflow file, or `-d DIR`. Commands that only read records (`watch`, `status`, `logs`, `report`, `control`, `clean`) take the workflow path only to find that directory, and work without it from inside the working directory. `--target` applies to the commands that read the workflow.

RULE, wherever a command or option takes one, is a rule's name or its step and sample as `STEP/SAMPLE`, such as `align/S2` for the rule `S2__align`. A rule has a sample when `kanit prepare` wrote it for a sample-sheet row, when its name has the form `SAMPLE__STEP`, or when it sets `sample`; a step and sample that two rules share names neither of them, so use their names. `explain` and `logs` also take the path of a file the rule writes: an output, its log, its benchmark or a diagnostic. It is read from the current directory first, then as the workflow spells it. A rule of the same name comes first, so write `./NAME` for the file. `graph --why` takes two of them: `--why trim/S1:count/S1`.

An option's value is the next word, or follows `=` in the same word, as in `--launch=ID`; an empty word is never taken as a value, nor is a word that starts with `-`, except `-` alone and a word that starts with `-` and a digit, such as `-1`. After `--`, every word is the workflow or an argument, even one that starts with `-`. `-d` must name a directory, and WORKFLOW a file. `--launch ID` takes a launch ID, as `status --history` lists them, never a path.

Output on a terminal uses colors unless `--no-color` is given, the environment variable `NO_COLOR` is set to a non-empty value, or `TERM` is `dumb`. Output to a file or a pipe never has colors.

## init

```text
kanit init [FILE] [--template]
```

Writes a commented starter workflow to `FILE` (default `workflow.toml`). With `--template`, writes a commented pipeline template instead (default `pipeline.toml`) and a `samples.tsv` beside it, for `kanit prepare`. It never overwrites an existing file.

## prepare

```text
kanit prepare [TEMPLATE] [--params FILE] [-o WORKFLOW] [--check]
```

Writes the workflow a pipeline template describes ([Writing workflows](Writing-Workflows.md#prepare-from-a-template)): TEMPLATE defaults to `pipeline.toml` and WORKFLOW, given with `-o` or `--output`, to `workflow.toml` beside it. The result is checked as `validate` would before it replaces WORKFLOW; one that is not valid is kept beside it as `WORKFLOW.prepare-tmp` to read, with exit status 2. `--check` leaves WORKFLOW as it is (it checks the result in a temporary file under `$TMPDIR` that it removes): it prints the rules the template would add, remove and change against WORKFLOW, and whether the other tables changed, and exits 1 if anything would. `--params FILE` names a run file: its `[workflow]` keys and `[params]` take the place of the template's one by one, its `[samples]` replaces the template's with a sheet read beside it, and the workflow goes beside it (`workflow.toml`), so one template serves every run. A run file holds no other table.

## schema

```text
kanit schema
```

Prints a JSON Schema of the workflow format: every table and key `validate` accepts, with its type and a line of help, and no other key ([Writing workflows](Writing-Workflows.md#editor-support)).

## validate

```text
kanit validate [WORKFLOW] [--inputs]
```

Checks the file, every key and value, and the graph ([what it checks](Workflow-Reference.md#what-validate-checks-and-what-it-does-not)). It reports every problem it finds, up to 50 and a count of the rest, each with its line where it has one ([Troubleshooting](Troubleshooting.md#workflow-errors)). Prints `valid: NAME (R rules, S selected, G groups, H shared)`, then a `note:` line for a shared input or resource group no selected rule uses, and for a rule without `sample` among rules of its step that have one, which the per-sample views leave out, for a command that names an existing file its rule does not declare ([Undeclared files](Reuse-and-Resume.md#undeclared-files)), and for a declared path that stands in a command without the quotes it needs. Notes do not change the exit status. `--inputs` also lists every input that does not exist and that no rule writes, as `run` would refuse it, and exits 1 if there is one.

## plan

```text
kanit plan [WORKFLOW] [options]
```

Prints whether a run would run or reuse each selected rule, and why ([reasons](Reuse-and-Resume.md#plan-explain-run)): one row per step, with its tool and how many of its rules run and are reused, or with `--rules` one row per rule by step and sample; then `R to run, U to reuse`. A workflow whose rules are each their own step and have no sample gets one row per rule. `--json` prints every rule's decision as `{"v", "run", "take", "reuse", "from", "rules": [{"rule", "step", "sample", "run", "take", "reason"}]}`, and goes with none of `--rules`, `--summary` and `--budget`. With `--from DIR`, a rule whose result DIR has is counted as `take` ([Results from another run folder](Reuse-and-Resume.md#results-from-another-run-folder)). It exits 1 when `run` would refuse the launch: a selected rule with a missing input that no rule makes, an output changed outside kanit without `--rerun`, or an input that does not match `--input-manifest`, which it names on standard error. While a launch runs in the working directory, it says so: the rules that launch has not finished show their earlier records. `dry-run` is another name for `plan`.

| Option             | Argument | Meaning                                    |
| ------------------ | -------- | ------------------------------------------ |
| `--rules`          |          | one row per rule instead of one per step   |
| `--summary`        |          | count the decisions by reason instead      |
| `--json`           |          | every rule's decision as JSON              |
| `--budget`         |          | check every request against the budget     |
| `--max-threads`    | N        | with `--budget`: its threads; usable CPUs  |
| `--max-memory`     | SIZE     | with `--budget`: its memory; 3/4 of memory |
| `--from`           | DIR      | as `run --from` would                      |
| `--copied`         |          | as `run --copied` would                    |
| `--rerun`          |          | as `run --rerun` would                     |
| `--rerun-rule`     | RULE     | as `run --rerun-rule` would; repeatable    |
| `--input-manifest` | FILE     | as `run --input-manifest` would            |
| `--pass-env`       | NAME     | as `run --pass-env` would; repeatable      |
| `--threads`        | STEP=N   | as `run --threads` would; repeatable       |

`--budget` then checks the threads of each rule that would run, a reused rule needing none, and its memory with its shared inputs, each counted once, and a container rule's Podman client, against the budget a launch with the same `--max-threads` and `--max-memory` would have: it names each rule that does not fit, a shared input it cannot measure, a shared input that a rule still has to write, and the largest need, and exits 1 when `run` would refuse the launch.

On standard error, `plan` notes each rule that is reused although a file its command names changed since it ran and the rule does not declare it ([Undeclared files](Reuse-and-Resume.md#undeclared-files)). `--json` lists them as `undeclared_changed`, each with its `rule` and `path`.

## explain

```text
kanit explain [WORKFLOW] RULE|PATH [options]
```

Shows one rule's decision. For a rule that has a record and whose producers do not run, it also shows each part of its key against the record: `command`, `environment`, `request`, `writes`, `inputs`, `producers` and `engine key`, each `same` or `changed`, then what changed: the environment variables, the request, the inputs with their old and new identities, or the producers that run. It also lists the existing files that the command names and the rule does not declare, with those that changed since the rule ran. It takes the options of `plan` that change a decision: `--rerun`, `--rerun-rule`, `--input-manifest`, `--pass-env` and `--threads`.

## graph

```text
kanit graph [WORKFLOW] [options]
```

Shows the selected rules and what links them, in layers: as text on a terminal, Graphviz DOT when the output goes to a file or a pipe, or JSON ([Writing workflows](Writing-Workflows.md#check-before-running)).

| Option     | Argument | Default | Meaning                                         |
| ---------- | -------- | ------- | ----------------------------------------------- |
| `--layer`  | LAYER    | `rules` | `rules`, `files`, `resources` or `all`          |
| `--by`     | `step`   |         | one node per step instead of per rule           |
| `--focus`  | EXPR     |         | a rule with its upstream or downstream rules    |
| `--why`    | FROM:TO  |         | one path of rules from FROM to TO               |
| `--users`  | NAME     |         | a shared input, its writers and its users       |
| `--format` | FORMAT   | text    | `text`, `dot` or `json`; `dot` off a terminal   |

- `rules` links each rule to the rules that read its outputs, naming the file; `files` puts the files between them, with each written file inside a directory input linked to it; `resources` adds each shared input, the rules that write it (`loads`) and the rules that map or join it, and each resource group with the units its rules take; `all` is `files` and `resources`.
- `--focus +RULE` keeps RULE and every rule it depends on, `RULE+` the rules depending on it, `+RULE+` both, and a number limits the levels: `2+RULE`, `RULE+1`.
- Give at most one of `--focus`, `--why` and `--users`. `--why` follows only the rules `--target` selects, and exits 1 when no path leads from FROM to TO. A rule named with digits makes some `--focus` texts read two ways, such as `12+`: the reading that names a rule of the workflow wins.
- JSON follows the Cytoscape elements shape: `{"elements": {"nodes": [{"data": ...}], "edges": [{"data": ...}]}}`, each node with `id`, `kind` (`rule`, `step`, `file`, `shared`, `group`) and `label`, each edge with `source`, `target` and `kind` (`input`, `produces`, `consumes`, `within`, `maps`, `joins`, `loads`, `takes`).

## run

```text
kanit run [WORKFLOW] [options]
```

Runs the selected rules that are not reusable. The run log goes to standard error and to the launch's `launch.log`, and the summary to standard output, as text wherever it goes and as one line of JSON with `--json` ([Running workflows](Running-Workflows.md#starting-a-launch)).

| Option               | Argument   | Default           | Meaning                                    |
| -------------------- | ---------- | ----------------- | ------------------------------------------ |
| `--max-threads`      | N          | usable CPUs       | thread budget                              |
| `--max-memory`       | SIZE       | 3/4 of memory or cgroup | memory budget, such as `60G`         |
| `-j`, `--jobs`       | N          | `--max-threads`   | most rules running at once                 |
| `-k`, `--keep-going` |            | off               | run independent rules after a failure      |
| `-r`, `--retry`      | N          | 0                 | retries of rules that set none             |
| `--retry-on`         | LIST       | all               | failures retried: `memory,timeout,signal,exit,output` |
| `--timeout`          | DURATION   | none              | limit of rules that set none, such as `2h` |
| `--min-free-disk`    | SIZE       | 10G or 5%         | start no rule below this free space, or `0` |
| `--check-reads`      |            |                   | one rule at a time; report undeclared reads |
| `--from`             | DIR        |                   | take the results the run folder DIR has    |
| `--copied`           |            | off               | with `--from`: DIR was copied              |
| `--rerun`            |            | off               | run every selected rule                    |
| `--rerun-rule`       | RULE       |                   | run RULE even if reusable; repeatable      |
| `--input-manifest`   | FILE       |                   | check external inputs against digests      |
| `--pass-env`         | NAME       |                   | pass and key a variable; repeatable        |
| `--threads`          | STEP=N     |                   | N threads for STEP's rules; repeatable     |
| `--grace`            | DURATION   | 10s               | wait before killing a stopped rule         |
| `--slice`            | NAME.slice |                   | put the run's scope in this systemd slice  |
| `--no-isolation`     |            | off               | no scope, cgroups or network namespace     |
| `-q`, `--quiet`      |            | off               | only failures, warnings and commands       |
| `-v`, `--verbose`    |            | off               | also a line for every rule that starts     |
| `--json`             |            | off               | the summary as one line of JSON            |
| `--no-color`         |            | off               | no colors on a terminal                    |

- Sizes take `K`, `M`, `G` or `T`, at least `1M`; a plain number is MiB. Durations take `s`, `m`, `h` and `d`; a plain number is seconds, and `--grace 0` or `--grace 0s` kills at once.
- `--threads STEP=N` gives every rule of step STEP a request of N threads in this launch, for trying another thread count without editing the workflow. The request is part of each rule's key, so those rules run again with it, and again with the workflow's request in a launch without it ([Resources and scheduling](Resources-and-Scheduling.md#trying-another-thread-count)).
- The [input manifest](Reuse-and-Resume.md#input-manifests) is a JSON object of absolute paths to `"sha256:<hex>"` digests, or to a digest with a stamp.
- `--slice` places the run's scope, so it needs isolation: `run` refuses it with `--no-isolation`.
- Without `--min-free-disk`, the floor is the smaller of 10 GiB and 5% of the working directory's file system ([Resources and scheduling](Resources-and-Scheduling.md)).
- `--check-reads` runs the selected rules again, as `--rerun` does, or only those named with `--rerun-rule`, one at a time ([Checking declared inputs](Running-Workflows.md#checking-declared-inputs)).

## watch

```text
kanit watch [WORKFLOW] [--once] [--interval MS] [--launch ID] [--no-color]
```

Shows the newest launch, or `--launch ID`. On a terminal it is interactive ([keys](Watching-a-Launch.md#keys)); otherwise it prints the same view as text every interval until the launch ends, and with `--once` it prints one. A launch whose engine ended without recording its end shows as `unfinished`, and `watch` exits 1.

| Option       | Argument | Default | Meaning                          |
| ------------ | -------- | ------- | -------------------------------- |
| `--once`     |          | off     | print the view once as text      |
| `--interval` | MS       | 1000    | refresh period                   |
| `--launch`   | ID       | newest  | the launch to show               |
| `--no-color` |          | off     | no colors on a terminal          |

## status

```text
kanit status [WORKFLOW] [--history [N]] [--json] [--launch ID] [--no-color]
```

Prints the summary of the newest launch, or `--launch ID`, while it runs or after it ended ([status](Watching-a-Launch.md#status)): its outcome and counts, a matrix of samples by steps or a list of steps, the failed and blocked rules, and the commands to type next. `--json` prints its `summary.json` instead, and while the launch runs the same fields so far, with `"status": "running"` and counts of the rules `running`, `waiting` and `pending`. A launch whose engine ended without recording its end, as when it was killed, shows what it recorded as `unfinished` and exits 1; with `--json` it also says so on standard error.

| Option       | Argument | Default | Meaning                                      |
| ------------ | -------- | ------- | -------------------------------------------- |
| `--history`  | [N]      | 10      | one line for each of the last N launches     |
| `--json`     |          | off     | `summary.json`, or the launches, as JSON     |
| `--launch`   | ID       | newest  | the launch to summarize                      |
| `--no-color` |          | off     | no colors on a terminal                      |

`--history` takes no `--launch`. With `--json` it prints an array of `{"launch", "status", "elapsed_s", "completed", "reused", "failed", "blocked", "cancelled", "error"}`.

When the newest launch was refused, `status` prints its summary and then that of the last launch that ran. `--json` prints the newest one only.

## wait

```text
kanit wait [WORKFLOW] [--timeout DURATION] [--launch ID] [--json] [--no-color]
```

Waits until the newest launch, or `--launch ID`, has ended, and says nothing until then ([wait](Watching-a-Launch.md#wait)). It then prints the launch's summary, as `status` does, and exits with the status its `kanit run` ended with. A launch that ended before is answered at once. One whose engine ended without recording its end, as when it was killed, exits 1.

| Option       | Argument | Default | Meaning                                      |
| ------------ | -------- | ------- | -------------------------------------------- |
| `--timeout`  | DURATION | none    | wait at most this long; `0` only looks       |
| `--launch`   | ID       | newest  | the launch to wait for                       |
| `--json`     |          | off     | print `summary.json` instead of the text     |
| `--no-color` |          | off     | no colors on a terminal                      |

When the time of `--timeout` is over, `wait` says so on standard error and exits 124. The launch goes on.

## logs

```text
kanit logs [WORKFLOW] [RULE|PATH] [options]
```

Prints the standard output and error of the rule's newest attempt, then, without `--stdout` or `--stderr`, the [diagnostics](Writing-Workflows.md#diagnostics) it kept if it failed. Without RULE it prints every failed attempt of the newest launch, or of `--launch ID`. Each stream opens with one line naming it, the rule, the attempt, how it ended and the stream's size, such as `stderr  align/S2  attempt 1  failed, exit 2  1.2 KiB`, or `(empty)`; one stream of one rule prints without it; `--follow` prints the streams as they grow until the attempt ends, or its launch stops running, then the diagnostics. With `--follow` and neither `--launch` nor `--attempt`, a rule that the running launch has yet to start is waited for, and its new attempt is followed; one that the launch reuses or blocks shows its newest recorded attempt.

| Option             | Argument | Meaning                                         |
| ------------------ | -------- | ----------------------------------------------- |
| `--stdout`         |          | standard output only                            |
| `--stderr`         |          | standard error only                             |
| `-n`, `--lines`    | N        | only the last N lines of each stream            |
| `--launch`         | ID       | look in this launch                             |
| `--attempt`        | N        | this attempt instead of the newest              |
| `-f`, `--follow`   |          | print the output as it grows, until it ends     |

Give `--stdout` or `--stderr`, not both; without either, `logs` prints both streams.

## control

```text
kanit control [WORKFLOW] stop RULE
kanit control [WORKFLOW] retry RULE
kanit control [WORKFLOW] cancel
```

Sends a command to the running launch ([Steering a running launch](Running-Workflows.md#steering-a-running-launch)). It fails if the newest launch has ended or is ending, if no engine runs it any longer, or if RULE is not one of the rules the launch runs.

## report

```text
kanit report [WORKFLOW] [options]
```

Reports on the newest launch, or on `--launch ID` ([Reports](Reports.md)).

| Option           | Argument              | Default | Meaning                                 |
| ---------------- | --------------------- | ------- | --------------------------------------- |
| `--launch`       | ID                    | newest  | the launch to report on                 |
| `--format`       | `tsv`, `json`, `html` | `tsv`   | attempt table, or a self-contained page |
| `--json`         |                       |         | the same as `--format json`             |
| `-o`, `--output` | FILE                  | stdout  | write the report to FILE                |
| `--bottlenecks`  |                       |         | what limited the launch                 |
| `--suggest`      |                       |         | suggested threads and memory per step   |
| `--compare`      | OTHER                 |         | compare with another launch             |
| `--methods`      |                       |         | what produced the recorded results      |

`--compare` takes a launch ID, a launch directory, or a working directory for its newest launch. Give at most one of `--suggest`, `--compare`, `--bottlenecks` and `--methods`. `--methods` describes the results recorded in the working directory, whatever launches made them, so it takes no `--launch`; it prints text, or JSON with `--format json` ([Reports](Reports.md#methods)). `--format` applies to the attempt table and to `--suggest`, which prints a table on a terminal, and TSV, or JSON with `--format json`, to a file or a pipe; `--compare` and `--bottlenecks` print text. The HTML page is not printed onto a terminal: write it with `-o`, or redirect standard output. Two formats, such as `--json --format tsv`, are refused.

## verify

```text
kanit verify [WORKFLOW] [--copied] [--content] [--json]
```

Checks that every recorded output of the selected rules still has its recorded identity. `--copied` first takes the files of a copied run folder for the recorded ones, where size and modification time agree, or the bytes where a digest is known ([Copied folders](Reuse-and-Resume.md#copied-folders)). `--content` also compares each output's bytes with its stored digest, and stores a digest for every output that has none. Prints `missing`, `changed` or `content` lines for differences, each with the rule's step and sample and the output's path, a `removed` line for each output `clean --intermediates` removed, an `unrecorded` line with the step and sample of each selected rule with no record to check, and a final count, such as `12 outputs checked: all match; 1 selected rule has no record to check`. `--json` prints `{"v", "checked", "by_content", "digests_stored", "copies_taken", "removed", "unrecorded", "ok", "findings": [{"rule", "step", "sample", "finding", "path"}]}` instead. It exits 1 on a difference, and when a selected rule has no record, since nothing then vouches for its outputs. Without records it creates no `.kanit/`.

## clean

```text
kanit clean [WORKFLOW] [--keep N] [--previous] [--intermediates] [--step STEP]... [--dry-run]
```

Removes containers that earlier launches left behind. `--keep N` also removes all but the newest N launch directories, keeping every launch that holds a rule's recorded attempt. `--previous` removes the earlier outputs that attempts moved into `previous/`, in every launch, and keeps the rest of each launch. Both keep what a launch killed during an attempt moved aside, which the next launch puts back, and say so. `--intermediates` removes the outputs the workflow marks `intermediate`, and `--step STEP` (repeatable, implying `--intermediates`) every recorded output of a step, from the records alone when no workflow file is given; a file goes only once its rule and every rule reading it completed, as it was recorded, and later launches reuse those rules ([Cleaning up](Records.md#cleaning-up)). `--intermediates` also removes the `scratch/` directory of every completed attempt; a failed attempt keeps its own. `--dry-run` removes nothing: it names each launch directory `--keep` would remove, and each launch whose `previous/` directories `--previous` would remove, with how many and their size, and counts the containers. A `previous/` that cannot be removed is named, the others are removed, and `clean` exits 1. While a launch runs, `clean` refuses with `a launch is running in DIR; clean after it ends`.

## completion

```text
kanit completion bash
```

Prints a bash completion script: `source <(kanit completion bash)`. It completes the commands, the options of each command, the `control` commands, rule names after `--target` and `--rerun-rule` and for `explain`, `logs` and `control`, and launch IDs after `--launch` and `--compare`.

## help and version

```text
kanit help [COMMAND]
kanit COMMAND --help
```

`kanit help` lists the commands grouped by job. `kanit help COMMAND`, `kanit COMMAND --help` and `kanit COMMAND -h` show a command's usage, options with their defaults, and examples. `kanit version` (or `--version`) prints the version, such as `kanit 0.9.5`.

A mistyped command or option is named in the error with the one probably meant:

```text
kanit: unknown option '--max-thread' for run; did you mean '--max-threads'?
Run 'kanit help run' for its options.
```

## Exit statuses

- `0`: success. For `run`, no rule failed, was blocked or was left unstarted; a rule stopped with `kanit control stop` that nothing depends on counts as `cancelled` and still allows 0.
- `1`: `run` had a failed or blocked rule, or with `--check-reads` found an undeclared read, or was refused by changed outputs, an input manifest mismatch or another running launch; `verify` found a difference; `validate --inputs` found a missing input, `plan` a launch `run` would refuse, `plan --budget` a rule that does not fit, or `prepare --check` a change; a file could not be written; or there is nothing recorded to show or act on: no launch for `watch`, `status`, `report` or `control`, no attempt for `logs`, a launch that has ended or a rule it does not run for `control`, a launch holding the lock for `verify` or `clean`.
- `2`: an invalid command line or workflow: an unknown command or option, a missing or invalid value, options that exclude each other, an argument the command does not take, a rule or target that does not exist, or a launch refused before it started: by the workflow or its budget, a missing input or image, an input manifest that cannot be read, or isolation that cannot be set up.
- `124`: the time of `wait --timeout` was over before the launch ended.
- `130`: `run` was interrupted, or cancelled with `kanit control cancel`.

`wait` exits with the status of the launch it waited for.
