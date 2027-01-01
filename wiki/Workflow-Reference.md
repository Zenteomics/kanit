Every table and key kanit reads in a workflow file, with its type, default and limits. The guide pages explain what each one is for; this page is for looking things up. kanit reads workflow format 1.

## Example

<details>
<summary>A workflow that uses every table</summary>

```toml
[workflow]
name = "example"
version = "2026.10"
format_version = 1

[defaults]
threads = 1
memory = "1G"

[resource_groups.disk]
max = 2

[shared.index]
path = "ref/bowtie2"

[shared.genome]
path = "ref/star"
container = "quay.io/biocontainers/star:2.7.11b--h5ca1c30_8"
# Containers see the working directory, here /data/project, at its own path.
command = """STAR --genomeDir /data/project/ref/star --genomeLoad LoadAndExit \
  --outFileNamePrefix /tmp/"""
memory = "32G"
timeout = "30m"
retries = 1

[[rules]]
name = "align_s1"
step = "align"
sample = "s1"
category = "alignment"
tool = "bowtie2"
version = "bowtie2 --version | head -1"
input = ["trimmed/s1_1.fq.gz", "trimmed/s1_2.fq.gz"]
output = ["aligned/s1.bam"]
shell = """bowtie2 --mm -p $KANIT_THREADS -x ref/bowtie2/genome \
  -1 trimmed/s1_1.fq.gz -2 trimmed/s1_2.fq.gz \
  | samtools view -b -o aligned/s1.bam -"""
priority = 10
retries = 1
timeout = "2h"
log = "logs/align_s1.log"
benchmark = "benchmarks/align_s1.json"
cutoff = false

[rules.resources]
threads = 8
memory = "2G"
groups = { disk = 1 }
shared = ["index"]

[[rules]]
name = "star_s1"
input = ["reads/s1_1.fq.gz", "reads/s1_2.fq.gz"]
output = ["star/s1/Aligned.out.bam"]
diagnostics = ["star/s1/Log.out"]
container = "quay.io/biocontainers/star:2.7.11b--h5ca1c30_8"
workdir = "star/s1"
links = { "r1.fq.gz" = "reads/s1_1.fq.gz", "r2.fq.gz" = "reads/s1_2.fq.gz" }
shell = """STAR --genomeDir /data/project/ref/star --genomeLoad LoadAndKeep \
  --runThreadN $KANIT_THREADS --readFilesCommand zcat \
  --readFilesIn r1.fq.gz r2.fq.gz --outSAMtype BAM Unsorted"""

[rules.resources]
threads = 8
memory = "4G"
shared = ["genome"]
```

</details>

## Conventions

- **Unknown keys are errors**, in every table. The message names the line and, when one is close, the key you probably meant.
- **Names** of rules, shared inputs and resource groups are ASCII letters, digits, `_`, `.` and `-`, starting with a letter or digit. A rule's name is also the name of the directory that keeps its attempts, so it has at most 255 characters, and a shared input's at most 233.
- **Paths** name files or directories explicitly. They cannot be empty, contain control characters, `*`, `?`, `[`, `]`, `{` or `}`, contain `://`, or start with `gh:`. Relative paths resolve against the working directory.
- **Sizes** are strings: digits with an optional suffix `K`, `M`, `G` or `T`, in either case, in powers of 1024, without a sign or `_`. A plain number is MiB, so `"512"` and `"512M"` are equal. A `K` size rounds up to whole MiB, so `"1536K"` is 2 MiB. A size below 1 MiB, such as `"512K"`, is refused.
- **Durations** are strings: digits for seconds, or digits with the units `s`, `m`, `h` and `d`, such as `"90s"`, `"30m"`, `"2h"` or `"1h30m"`. They must be above 0.

## [workflow]

| Key              | Type    | Default  | Meaning                    |
| ---------------- | ------- | -------- | -------------------------- |
| `name`           | string  | required | names the workflow         |
| `version`        | string  | `""`     | your version label         |
| `description`    | any     | none     | for readers; kanit ignores |
| `author`         | any     | none     | for readers; kanit ignores |
| `format_version` | integer | 1        | must be 1 when given       |

## [defaults]

| Key       | Type    | Default | Meaning                        |
| --------- | ------- | ------- | ------------------------------ |
| `threads` | integer | 1       | threads of rules that set none |
| `memory`  | size    | none    | memory of rules that set none  |

- `threads` is a whole number from 1. Both values are checked where they are declared, even when every rule sets its own.

## [resource_groups.NAME]

| Key   | Type    | Default  | Meaning                  |
| ----- | ------- | -------- | ------------------------ |
| `max` | integer | required | capacity, at least 1     |

A rule takes units with `groups = { NAME = count }` in its resources; a count must be between 1 and the group's `max`. See [Resource groups](Resources-and-Scheduling.md#resource-groups).

## [shared.NAME]

A shared entry without `container` is a file input, held in memory by a holder process:

| Key    | Type | Default  | Meaning                   |
| ------ | ---- | -------- | ------------------------- |
| `path` | path | required | file or directory to hold |

An entry with `container` is a service:

| Key         | Type     | Default  | Meaning                          |
| ----------- | -------- | -------- | -------------------------------- |
| `container` | image    | required | local image to run               |
| `command`   | string   | required | loads the index, then exits 0    |
| `memory`    | size     | required | memory the service holds         |
| `path`      | path     | none     | mounted read-only in the service |
| `timeout`   | duration | none     | time allowed to become ready     |
| `retries`   | integer  | 0        | restarts before it is ready      |
| `mounts`    | table    | none     | host path = path in the image    |

- `path` is also an input of every rule that uses the shared input.
- Every file in a file input is mapped: a FIFO, socket or device in it refuses the launch.
- Rules can write a shared input's `path`, or files inside it. They run before the rules that use the input, which may not write there themselves.
- `command`, `memory`, `timeout`, `retries` and `mounts` belong to services only.
- See [Shared inputs](Resources-and-Scheduling.md#shared-inputs) and [Shared services](Containers-and-Services.md#shared-services).

## [[rules]]

| Key            | Type        | Default                | Meaning                              |
| -------------- | ----------- | ---------------------- | ------------------------------------ |
| `name`         | string      | required               | unique rule name                     |
| `input`        | paths       | `[]`                   | files and directories it reads       |
| `output`       | paths       | required               | files it writes, at least one        |
| `shell`        | string      | required               | the command line                     |
| `threads`      | integer     | `[defaults]`, else 1   | whole number, from 1                 |
| `memory`       | size        | `[defaults]`           | the memory request                   |
| `memory_max`   | size        | the budget             | most memory a retry for memory gets  |
| `disk`         | size        | none                   | space it expects to write            |
| `priority`     | integer     | 0                      | higher starts first                  |
| `retries`      | integer     | `--retry`, else 0      | extra attempts                       |
| `retry_on`     | strings     | `--retry-on`, else all | failures its retries cover           |
| `timeout`      | duration    | `--timeout`, else none | limit per attempt                    |
| `log`          | path        | none                   | copy of stdout and stderr            |
| `benchmark`    | path        | none                   | JSON summary of a completed attempt  |
| `diagnostics`  | paths       | `[]`                   | files kept when an attempt fails     |
| `intermediate` | bool, paths | `false`                | outputs clean may remove             |
| `version`      | string      | none                   | command that prints the tool version |
| `cutoff`       | boolean     | `false`                | key consumers on output bytes        |
| `workdir`      | path        | none                   | directory the command starts in      |
| `links`        | table       | none                   | link name = input, in `workdir`      |
| `container`    | image       | none                   | run in this local image              |
| `mounts`       | table       | none                   | host path = path in the image        |
| `step`         | string      | from `name`            | pipeline step it is an instance of   |
| `sample`       | string      | from `name`            | data it works on                     |
| `category`     | string      | none                   | group of steps it belongs to         |
| `tool`         | string      | from `container`       | program it runs                      |
| `resources`    | table       | none                   | the request, below                   |

- Every rule needs a memory request: `memory`, in `resources`, or in `[defaults]`.
- `priority` is any integer; negative ones start after the default, 0.
- `memory_max` cannot be below `memory`.
- `output`, `log` and `benchmark` are relative paths inside the working directory, without `..` and outside `.kanit/`. Each names a file, not a directory. If an output already exists, it must be a regular file. `input` paths may lie anywhere.
- A path one rule writes as a file cannot be a directory that another output, log, benchmark or workdir lies in, and two logs or benchmarks cannot be hard links to one file.
- A workflow declares at least one rule. `workflow.name` and each rule's `shell` must not be empty, and a `shell` cannot hold a NUL byte, which Bash would drop.
- `output`, `log`, `benchmark` and `workdir` name their real path: one that passes through a symlinked directory, or a symlink that points nowhere, is an error, since the file would have a second name that the graph does not see.
- An input that is a directory depends on every rule that writes an output, log or benchmark inside it, or has its workdir there, so it is read once they have completed. A rule's own outputs, log, benchmark and workdir cannot lie inside its directory input, which they would change while it runs; an input of `.` is therefore an error for any rule.
- `diagnostics` are relative paths inside the working directory, without `..` and outside `.kanit/`. They are only read, after a failed attempt; they are not outputs, and not part of the rule key.
- `version` is a command run once per launch, in the rule's image or on the host, whose output is recorded as the tool's version; it is not part of the rule key ([Writing workflows](Writing-Workflows.md#tool-versions)).
- An input that reaches another rule's output, or a directory it writes into, through a symlink is an error: declare the output's own path, so the dependency is visible.
- An input whose `..` follows a symlink, such as `link/../file` where `link` points into another directory, is an error: the program would read another file than the path spells. Write the path without `..`.
- `workdir` is a directory below the working directory, made before each attempt. `links` needs a `workdir`, and each link points at one of the rule's inputs; link names are plain file names, and a link cannot stand where a rule writes its output, log or benchmark, since writing there would change the input.
- `mounts` needs a `container`. Each source is also an input of the rule, a local path. Targets are absolute paths in the image other than `/`, without `..`.
- `step`, `sample`, `category` and `tool` are UTF-8 labels of 1 to 200 characters without control characters. They are not part of the rule key, so changing one reruns nothing. [Concepts](Concepts.md#steps-samples-categories-and-tools) defines them and says how undeclared ones are derived.

## [rules.resources]

Written as a table after the rule, or inline as `resources = { ... }`:

| Key       | Type    | Default        | Meaning                        |
| --------- | ------- | -------------- | ------------------------------ |
| `threads` | integer | rule, defaults | overrides the rule's `threads` |
| `memory`  | size    | rule, defaults | overrides the rule's `memory`  |
| `memory_max` | size  | rule           | overrides the rule's `memory_max` |
| `disk`    | size    | rule           | overrides the rule's `disk`    |
| `groups`  | table   | none           | group name = units             |
| `shared`  | names   | `[]`           | shared inputs it uses          |

- Every group and shared input named must be declared.
- Only container rules can use a service, and a rule can use one service.

## Pipeline templates

The file `kanit prepare` reads ([Writing workflows](Writing-Workflows.md#prepare-from-a-template)). `[workflow]`, `[defaults]`, `[resource_groups.NAME]` and `[shared.NAME]` are as above and are copied into the workflow; their values may name `[params]` values as `{name}`.

| Table          | Key        | Type   | Meaning                                    |
| -------------- | ---------- | ------ | ------------------------------------------ |
| `[samples]`    | `sheet`    | path   | TSV, or CSV for `.csv`, by the template    |
| `[samples]`    | `names`    | names  | the samples, without a sheet               |
| `[samples]`    | `defaults` | table  | a column's value where a row has none      |
| `[params]`     | any name   | value  | a string, number or boolean for `{name}`   |
| `[[steps]]`    | `name`     | name   | the step, required                         |
| `[[steps]]`    | `for_each` | string | `"sample"`: one rule per sample            |
| `[[steps]]`    | `enabled`  | bool   | `false`: the step writes no rules          |
| `[[steps]]`    | rule keys  |        | as in `[[rules]]`                          |

- `[samples]` takes `sheet` or `names`, not both. Either lists at least one sample. The sheet has a header line with a `sample` column; each row has every column filled, except a column `defaults` names (`defaults = { adapter = "CTGTC", umi = "" }`): its empty cells take the default, and a column the sheet lacks takes it on every row. A default is a string, taken as written, and may be empty; it cannot be given for `sample` or for a column named like a placeholder. Empty lines and lines starting with `#` are skipped, and a UTF-8 byte order mark at the start is ignored. In a CSV sheet, a field in double quotes may hold commas, and `""` in it is one quote; a quoted field ends on its line. Sample names follow the [rules for names](#conventions).
- A step takes every `[[rules]]` key except `step` and `sample`, which `prepare` sets, and `name`, which names the step. A template has no `[[rules]]`: a step without `for_each` is one rule.
- `{name}` takes, in order: the row's column (in a `for_each` step), a param, `{step}`, and in `shell` `{input}`, `{output}` and `{threads}`. The keys of a table, such as the names in `links`, are filled the same way. `{threads}` becomes `${KANIT_THREADS}`, which expands when the rule runs to the threads it gets, a `--threads` override included. In `shell`, `version` and a service's `command`, `{name:q}` is the value quoted as one shell word (in single quotes unless every character is a letter, digit or one of `_-./:=@%+,`), `{input:q}` and `{output:q}` quote each path, and `{threads:q}` is `${KANIT_THREADS}`; `:q` anywhere else is an error. A param may not share a column's name, and neither may be named `step`, `input`, `output` or `threads`, which `prepare` fills itself.
- `enabled` is `true`, `false`, or a string that is one of them once its params are filled, such as `enabled = "{use_starz}"`; anything else is an error, and so is a sample-sheet column, since a step writes rules for every sample or none. A step without it is enabled. A step whose `enabled` is false writes no rules and its params need no values, so two steps, the routes of one step, may share a name and outputs while one of them is enabled. A `[shared.NAME]` that only such steps name is left out, and is not filled from params. The workflow's opening comment and `prepare`'s output name the steps left out.
- In a step without `for_each`, a list element naming a column becomes one element per sample; a column anywhere else in such a step is an error.
- An unknown `{name}` is an error except in `shell`, `version` and a service's `command`, where it stays as written; when it is a typo away from a column, param or placeholder, `prepare` prints a note naming that one. `${name}` is the shell's variable and always stays as written, also for a name `prepare` knows.

### Run files

The file `kanit prepare TEMPLATE --params FILE` reads beside a template, so one template serves many runs. It holds only these tables; any other is an error.

| Table        | Effect on the template's table              |
| ------------ | ------------------------------------------- |
| `[workflow]` | each key replaces the template's key        |
| `[params]`   | each value replaces the template's value    |
| `[samples]`  | replaces it whole; `sheet` is beside FILE   |

- Tables the run file leaves out come from the template unchanged.
- The workflow is written beside the run file as `workflow.toml`; `-o FILE` writes FILE instead.

## What validate checks, and what it does not

`kanit validate` checks everything above and the graph: every key, every value, every name, unique outputs, and the absence of cycles. Some things are checked only when a launch starts, because they depend on the machine and the files, and only for the selected rules:

- An input that no rule produces must exist; otherwise `kanit run` refuses with `missing input of rule NAME: PATH`, naming the directory input paths are relative to, and `kanit plan` shows `input missing: PATH`.
- The path of every shared file input that no rule of the launch writes is an input of its rules, so it must exist too. It may hold only files and folders; otherwise `kanit run` refuses with `shared input NAME (PATH): ...`.
- Every container image must be available locally; otherwise `kanit run` refuses with `container image NAME is not available locally; kanit does not pull images`.
- Every rule that runs must fit the budget of the launch, while a rule that is reused needs none; otherwise `kanit run` refuses with `rule NAME requests N threads; the run allows M`, or `rule NAME needs N MiB; the run allows M MiB`, which names what N includes beside the request: shared inputs, and the Podman client of a container rule.
