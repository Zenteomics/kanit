# Fusion calls on four Heyer 2019 samples

`prepare.sh` writes a kanit workflow, `main.toml`, that runs the fusion caller fdz on four samples of the Heyer 2019 data set with known fusions:

1. `subset_SAMPLE` takes the first PAIRS read pairs of each sample. It is a quick demonstration, not a random sample of the reads.
2. `classify_SAMPLE` classifies the read pairs against a refz reference.
3. `junctions_SAMPLE` searches the junctions of the pairs it kept.
4. `report` writes `expected.tsv`: for each sample, its known fusion and how many junctions between its two genes pass fdz's filters.

It shows these workflow features:

- **Shared inputs.** The four refz files that fdz reads nearly whole are declared as [shared inputs](../../wiki/Resources-and-Scheduling.md#shared-inputs), loaded once and counted once in memory admission. fdz maps `suffix.refz` too, but reads little of it.
- **A resource group.** `decompress` lets two subsets read compressed FASTQ at once.
- **Priorities.** `junctions` and `classify` rules start before other ready rules.
- **Logs and benchmarks.** Every rule of a sample writes its own log, and `classify` and `junctions` a benchmark file each.

## Running it

It needs fdz 0.2, the Heyer 2019 directory with its `samples.tsv`, and a refz reference directory with `refz.manifest`:

```sh
bash prepare.sh FDZ_BINARY HEYER2019_DIR REFZ_DIR PAIRS OUT_DIR
cd OUT_DIR
kanit plan main.toml
kanit run main.toml --max-threads 8 --max-memory 16G
kanit report --bottlenecks
```

The paths in `main.toml` are absolute, so the workflow runs only on the machine that prepared it.
