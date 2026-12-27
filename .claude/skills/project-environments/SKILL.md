---
name: project-environments
description: Reproducible project environments across Python and R — uv for Python, pak and renv for R, pixi when a project mixes languages or needs command-line tools, and Make as the language-neutral pipeline glue. Use when setting up a project, adding dependencies, or wiring analysis steps together.
---

# Project Environments

*Maintained in [python-skills](https://github.com/ab604/python-skills); r-skills carries an identical copy, kept in sync automatically. Edit it in python-skills.*

## Why the Set-up Looks Like This

Each language keeps the installer that is best at it: uv for Python, pak and
renv for R. When one project needs both, or needs command-line tools such as
samtools, pixi installs everything into one environment with one lockfile.
Make sits on top: every analysis step is a Make target that runs one script,
and steps pass **files** to each other (Parquet, not in-memory objects), so no
step needs to know what language any other step is written in.

## Choose by Project Shape

| Project | Environment | Lockfile(s) | Run steps with |
|---------|-------------|-------------|----------------|
| Python only | **uv** | `uv.lock` + `.python-version` | `uv run --frozen` |
| R only | **pak + renv** | `renv.lock` | `Rscript` (renv activates via `.Rprofile`) |
| Python + R, or any command-line tools (samtools, MACS3, …) | **pixi** | `pixi.lock` | `pixi run --frozen` |
| Archival / HPC hand-off | Container (Apptainer) built from one of the above | image digest | `apptainer exec` |

Commit every lockfile. A lockfile you do not commit reproduces nothing.

## uv (Python only)

```bash
uv init --python 3.13 myanalysis && cd myanalysis
uv python pin 3.13                       # writes .python-version: commit it
uv add polars seaborn great-tables pyarrow
uv add --dev pytest pytest-cov ruff
uv run --frozen pytest                   # --frozen: fail rather than re-lock
uv sync --frozen                         # rebuild the venv from uv.lock
```

Standalone tools that are not project dependencies: `uv tool install <tool>`.

## pak + renv (R only)

```r
renv::init(bare = TRUE)                  # project library + .Rprofile
options(renv.config.pak.enabled = TRUE)  # let renv install through pak
options(repos = c(stanli = "https://seantalts.r-universe.dev", getOption("repos")))
pak::pkg_install(c("dplyr", "bioc::DESeq2", "stanli"))
renv::snapshot()                         # write renv.lock: commit it
renv::restore()                          # elsewhere: rebuild from renv.lock
```

renv does not pin the R version itself; record it (renv.lock does) and manage
installed R versions with rig.

## pixi (Mixed Languages and Command-line Tools)

pixi installs conda packages from conda-forge and bioconda, and PyPI packages
using uv's resolver. R packages are conda builds named `r-<pkg>`; Bioconductor
packages are `bioconductor-<pkg>`.

```bash
pixi init myproject -c conda-forge -c bioconda && cd myproject
pixi add python=3.13 polars seaborn great_tables pyarrow   # conda names
pixi add r-base r-brms r-dplyr r-arrow bioconductor-deseq2
pixi add 'samtools>=1.21' macs3                            # without a floor: samtools 1.8
pixi add --pypi stanli marginaleffects                     # PyPI-only packages
pixi run --frozen python scripts/02_summarise.py
```

Rules learned the hard way:

- **Add packages with `pixi add`, never hand-write `"*"`, and check what it
  picked.** `pixi add` writes bounds (`>=0.3.3,<0.4`) around the version the
  solver chose, which can be very old: added after R and Bioconductor, plain
  `samtools` gave 1.8 (2018), and `'samtools>=1.21'` gave 1.25 with nothing else
  held back. Run `pixi list` and give a floor to any tool that looks old.
- **One solve covers every language**, so the least up-to-date package sets
  shared versions. Bioconda's DESeq2 built for R 4.5 only, which held the whole
  environment at R 4.5 while CRAN was on 4.6. Check `pixi list r-base` after
  adding Bioconductor packages.
- **conda-forge package names differ** from PyPI and CRAN: `great_tables`
  (not `great-tables`), `r-dplyr`, `bioconductor-deseq2`. Use `pixi search`.

### Packages with No Conda Build

Some packages exist only on CRAN-like repositories (for example stanli on
R-universe). Install them with pak from a pixi task, and make every R step
depend on that task. R-universe keeps only the current version, and pak ignores
a pin without saying so (`stanli@0.37.0` installed 0.45.0), so have the task check
the version and stop if it has changed. pixi does not track them: they are not
in `pixi.lock`, and they vanish whenever pixi recreates the environment.

```toml
# pixi.toml
[dependencies]
r-pak = ">=0.11"
r-jsonlite = ">=2.0"     # declare the extra's dependencies here so pak reuses them
c-compiler = ">=1.9"     # extras build from source against conda's R

[tasks]
install-r-extras = """Rscript -e 'options(repos = c(stanli = "https://seantalts.r-universe.dev", CRAN = "https://cloud.r-project.org")); pak::pkg_install("stanli", upgrade = FALSE, ask = FALSE); stopifnot(packageVersion("stanli") == "0.45.0"); stanli::stanli_install()'"""
```

Prebuilt Linux binaries from Posit Package Manager or R-universe target the
system R, not conda's R, so extras build from source: keep `c-compiler` (and
`cxx-compiler` if needed) in the environment. This can be slow: stanli
0.45.0 now ships its C++ runtime as source, and was under a third built after 18
minutes on a 16-core machine.

## Make as the Glue

Every step reads files and writes files. Make reruns a step only when one of
its inputs has changed, and the Makefile is the single, readable record of how
results were produced.

```makefile
# Pick the runner for this project's environment manager
RUN := pixi run --frozen          # mixed project
# RUN := uv run --frozen          # Python only
R   := $(RUN) Rscript
PY  := $(RUN) python

# pak-installed extras live inside .pixi, so this stamp disappears with the
# environment and the task reruns automatically
R_EXTRAS := .pixi/envs/default/.r-extras-installed

.PHONY: all clean
all: results/summary.parquet

$(R_EXTRAS): pixi.lock
	$(RUN) install-r-extras
	touch $@

data/processed/fit.parquet: R/01_fit.R data/raw/input.parquet | $(R_EXTRAS)
	@mkdir -p $(@D)
	$(R) $< $(word 2,$^) $@

results/summary.parquet: scripts/02_summarise.py data/processed/fit.parquet
	@mkdir -p $(@D)
	$(PY) $< $(word 2,$^) $@

clean:
	rm -rf data/processed results
```

### Alternative: Run Make Inside the Environment

When recipes call many command-line tools by bare name (`samtools`, `bwa`, or
reusable `.mk` modules), run Make itself inside pixi instead of prefixing every
recipe, and make the Makefile refuse to run outside it:

```makefile
# At the top of the Makefile
ifndef PIXI_PROJECT_ROOT
$(error Run inside the pixi environment: pixi run make $(MAKECMDGOALS))
endif

results/bam/%.sorted.bam: data/raw/%.fastq.gz
	bwa mem -t $(THREADS) $(GENOME) $< | samtools sort -o $@
```

```bash
pixi run make -j 8 all     # every recipe sees the environment's tools
make all                   # stops: "Run inside the pixi environment: ..."
```

pixi sets `PIXI_PROJECT_ROOT` in `pixi run` and `pixi shell`, which is what
the guard checks.

Conventions:

- One script per target. The script takes input and output paths as
  arguments; it never hard-codes them.
- `$<` is the script (the first prerequisite), `$(word 2,$^)` the first data
  input, `$@` the output.
- Use `--frozen` so a pipeline run never silently re-resolves the environment.
- Recipes are indented with a **tab**.

## Passing Data Between Languages

| Need | Use | Why |
|------|-----|-----|
| Tables | **Parquet** | Typed columns, compressed, read natively by polars, arrow (R), DuckDB |
| Querying large files from either side | **DuckDB** | Same SQL engine in R, Python and the shell |
| Stan models | the **`.stan` file** + JSON data | stanli samples the same program in R and Python |
| Small parameters | YAML or JSON | Human-readable, versionable |

Never pass `.rds`, `.qs2` or pickle files between languages: they are
language-private.

### One Stan Model, Two Languages

brms writes Stan code; stanli samples it from either language with the same
result. In a test, the brms-generated model sampled from Python gave the same
posterior means as brms in R (intercept 0.521 vs 0.520; slope 1.188 vs 1.188).

```r
# R step: export the model brms generates
writeLines(brms::make_stancode(y ~ x, data = d), "models/model.stan")
jsonlite::write_json(brms::make_standata(y ~ x, data = d), "models/data.json",
                     auto_unbox = TRUE, digits = NA)
```

```python
# Python step: sample the same program
import json
from pathlib import Path

import stanli

data = json.loads(Path("models/data.json").read_text())
fit = stanli.Model(stan_file="models/model.stan", data=data, seed=1).sample(chains=4, seed=1)
```

## Speed: What to Expect

From one test on Linux (16 cores, cold caches, single runs, network included),
for a stack of R + brms + DESeq2, Python + polars, and samtools/MACS3:

| Step | Time |
|------|------|
| pixi: whole stack, cold cache | 34 s |
| pixi: recreate environment, warm cache | 1.2 s |
| pixi: add one package | 1.9 s |
| uv: Python stack, cold cache | 12 s |
| uv: recreate venv, warm cache | 0.05 s |
| pak: R stack, cold cache (Bioconductor compiled from source) | 213 s |

pak's time is dominated by compiling Bioconductor packages; pointing it at a
Bioconductor binary repository would cut it. Treat all of these as orders of
magnitude, not benchmarks.

## Anti-Patterns

```bash
pip install polars                 # outside any lockfile: use uv add / pixi add
conda install samtools             # untracked env: use pixi add samtools
pixi add 'samtools=*'              # unbounded: let pixi add write the bounds
python scripts/run.py              # which Python? use uv run / pixi run
Rscript -e 'install.packages(...)' # inside pixi: untracked; use pixi add or the extras task
```
