#!/usr/bin/env bash
# Prepares a kanit workflow that runs fdz on four Heyer 2019 samples with
# known fusions: subset the reads, classify read pairs against a refz
# reference, search junctions and report the expected fusions. The refz files
# that fdz reads nearly whole are declared as shared inputs, loaded once and
# counted once in memory admission.
# Usage: prepare.sh FDZ_BINARY HEYER2019_DIR REFZ_DIR PAIRS OUT_DIR
set -euo pipefail
fdz=$(realpath "$1") heyer=$(realpath "$2") refz=$(realpath "$3") pairs=$4 out=$5
mkdir -p "$out"
lines=$((pairs * 4))
samples=(03JW 07KM 30RN 03NP)
{
  printf '[workflow]\nname = "heyer2019-fdz"\nversion = "1"\n\n'
  printf '[resource_groups.decompress]\nmax = 2\n\n'
  for f in annotation.refz transcripts.kmers genome.refz placements.refz; do
    printf '[shared.%s]\npath = "%s/%s"\n\n' "${f%%.*}" "$refz" "$f"
  done
  junctions=()
  for s in "${samples[@]}"; do
    row=$(awk -F'\t' -v s="$s" '$1 == s' "$heyer/samples.tsv")
    r1="$heyer/$(cut -f5 <<< "$row")" r2="$heyer/$(cut -f6 <<< "$row")"
    printf '[[rules]]\nname = "subset_%s"\ninput = ["%s", "%s"]\noutput = ["reads/%s_1.fastq", "reads/%s_2.fastq"]\n' "$s" "$r1" "$r2" "$s" "$s"
    printf 'shell = "head -n %d <(zcat %s) > reads/%s_1.fastq; head -n %d <(zcat %s) > reads/%s_2.fastq"\n' $lines "$r1" "$s" $lines "$r2" "$s"
    printf 'log = "logs/subset_%s.log"\n[rules.resources]\nthreads = 2\nmemory = "256M"\ngroups = { decompress = 1 }\n\n' "$s"

    printf '[[rules]]\nname = "classify_%s"\ninput = ["reads/%s_1.fastq", "reads/%s_2.fastq", "%s/refz.manifest", "%s"]\n' "$s" "$s" "$s" "$refz" "$fdz"
    printf 'output = ["classify/%s.gene_pairs.tsv", "classify/%s.qc.tsv", "classify/%s.kept_1.fastq", "classify/%s.kept_2.fastq"]\n' "$s" "$s" "$s" "$s"
    printf 'shell = "%s classify --refz %s/refz.manifest --spill --out classify/%s reads/%s_1.fastq reads/%s_2.fastq"\n' "$fdz" "$refz" "$s" "$s" "$s"
    printf 'priority = 10\nlog = "logs/classify_%s.log"\nbenchmark = "metrics/classify_%s.json"\n[rules.resources]\nthreads = 1\nmemory = "512M"\nshared = ["annotation", "transcripts", "genome", "placements"]\n\n' "$s" "$s"

    printf '[[rules]]\nname = "junctions_%s"\ninput = ["classify/%s.gene_pairs.tsv", "classify/%s.kept_1.fastq", "classify/%s.kept_2.fastq", "%s/refz.manifest", "%s"]\n' "$s" "$s" "$s" "$s" "$refz" "$fdz"
    printf 'output = ["junctions/%s.junctions.tsv"]\n' "$s"
    printf 'shell = "%s junctions --refz %s/refz.manifest --pairs classify/%s.gene_pairs.tsv --out junctions/%s classify/%s.kept_1.fastq classify/%s.kept_2.fastq"\n' "$fdz" "$refz" "$s" "$s" "$s" "$s"
    printf 'priority = 20\nlog = "logs/junctions_%s.log"\nbenchmark = "metrics/junctions_%s.json"\n[rules.resources]\nthreads = 1\nmemory = "512M"\nshared = ["annotation", "transcripts", "genome", "placements"]\n\n' "$s" "$s"
    junctions+=("junctions/$s.junctions.tsv")
  done
  printf '[[rules]]\nname = "report"\ninput = ["%s/samples.tsv"' "$heyer"
  printf ', "%s"' "${junctions[@]}"
  printf ']\noutput = ["expected.tsv"]\n'
  printf "shell = \"\"\"\nfor s in %s; do\n  awk -F'\\\\t' -v OFS='\\\\t' '\n" "${samples[*]}"
  printf '    FNR == NR { if ($1 == s) split($3, gene, "::"); next }\n'
  printf '    FNR == 1 { for (i = 1; i <= NF; i++) at[$i] = i; next }\n'
  printf '    $at["filters"] == "PASS" {\n      five = $at["five_prime_gene"]; three = $at["three_prime_gene"]\n'
  printf '      n += (five == gene[1] && three == gene[2]) || (five == gene[2] && three == gene[1])\n    }\n'
  printf '    END { print s, gene[1] "::" gene[2], n + 0 }\n'
  printf "  ' s=\$s %s/samples.tsv junctions/\$s.junctions.tsv\ndone > expected.tsv\"\"\"\n" "$heyer"
  printf '[rules.resources]\nthreads = 1\nmemory = "64M"\n'
} > "$out/main.toml"
echo "$out/main.toml"
