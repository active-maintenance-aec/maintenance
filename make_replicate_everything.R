# make_replicate_everything.R
# Output: <repo>/replication.yml, <repo>/replicate_everything/steps.R,
#   <repo>/tests/substantive/<id>.R
# Depends on: <repo>/run_all.R, the "# Output:" header of every maintained script it sources,
#   <repo>/README.qmd (subtitle and Article row), <repo>/original_manifest.csv,
#   <repo>/ground_truth/<repo>_ground_truth.csv, <repo>/errata_entries.csv,
#   the exhibit CSVs in <repo>/maintained/output/, github_sources.R beside this script
# Description: Write the adapter that lets replicateEverything (replicate-anything/registry)
#   run a maintenance repo as a folder-backed study. run_all.R stays the authority on what
#   runs and in what order; replication.yml is derived from it and is never edited by hand.
#   Rerun this whenever run_all.R, a script's Output header, the ground truth or the errata
#   change.
#
#   Usage: Rscript make_replicate_everything.R [--check] <repo_path> [<repo_path> ...]
#   --check writes nothing and exits 1 if a repo's committed adapter differs from what the
#   generator would write now; CI runs it on every repo that carries a replication.yml.
#
#   Errata: the exhibits are the maintained rewrite's output, not the published ones, so a
#   reader needs to know where they differ. The paper's abstract links the errata PDF,
#   and every exhibit an errata entry names (by its location, or through its claim_ids and
#   the ground truth's location column) says which entries concern it as published.
#
#   Steps written:
#     deposit       transform  download_original.R (checksum-verified fetch) and any other
#                              top-level script run_all.R sources before maintained/; writes
#                              outputs/deposit.csv, the tracked record of what it verified
#                              (original/ is gitignored, so a fresh clone has no other proof)
#     tab_<n>       table      runs the maintained script that writes table <n>, returns its CSV
#     fig_<n>       figure     runs the maintained script that writes figure <n>, returns its PNG
#     ground_truth  transform  ground_truth/build_ground_truth.R, the gate against the article
#   A script that writes two exhibits runs once for each; the cost of that is accepted for
#   a run that does exactly what the reader asked for.

library(tidyverse)
library(yaml)

source(file.path(
  dirname(str_remove(str_subset(commandArgs(), "^--file="), "^--file=")),
  "github_sources.R"
))

# Parse run_all.R ----
sourced_scripts <- function(repo) {
  read_lines(file.path(repo, "run_all.R")) |>
    str_subset("^\\s*source\\(here::here\\(") |>
    str_match('here::here\\(([^)]*)\\)') |>
    (\(m) m[, 2])() |>
    str_remove_all('"|\\s') |>
    str_replace_all(",", "/")
}

# Parse a script's Output header ----
# The header runs from "# Output:" to the next "# <Field>:" line, with continuation lines
# indented. Brace sets like figure_1.{pdf,png} expand to one path per extension.
script_outputs <- function(path) {
  header <- read_lines(path, n_max = 30)
  start <- str_which(header, "^# Output:")
  if (length(start) == 0) {
    return(character(0))
  }
  rest <- header[(start[1] + 1):length(header)]
  stop_at <- str_which(rest, "^# [A-Z][A-Za-z ]+:|^[^#]")[1]
  block <- c(header[start[1]], rest[seq_len(stop_at - 1)]) |> str_c(collapse = " ")
  paths <- str_extract_all(block, "output/[^,\\s]+")[[1]] |> str_remove("[.,;]$")
  map(paths, \(p) {
    braces <- str_match(p, "^(.*)\\.\\{([^}]*)\\}$")
    if (is.na(braces[1, 1])) p else str_c(braces[1, 2], ".", str_split_1(braces[1, 3], ","))
  }) |>
    list_c()
}

script_description <- function(path) {
  header <- read_lines(path, n_max = 30)
  start <- str_which(header, "^# Description:")
  if (length(start) == 0) {
    return(NA_character_)
  }
  rest <- header[(start[1] + 1):length(header)]
  stop_at <- str_which(rest, "^#\\s*$|^# [A-Z][A-Za-z ]+:|^[^#]")[1]
  c(header[start[1]], rest[seq_len(stop_at - 1)]) |>
    str_remove("^#\\s*(Description:)?\\s*") |>
    str_c(collapse = " ") |>
    str_extract("^.*?\\.(?=\\s|$)")
}

# Exhibits ----
# One row per published table or figure: its step id, the script that writes it, and the
# file the step returns (the CSV with the shortest name for a table, the PNG for a figure).
exhibit_rows <- function(repo, scripts) {
  maintained <- str_subset(scripts, "^maintained/") |>
    setdiff(c("maintained/helpers.R", "maintained/in_text_claims.R"))
  tibble(script = maintained) |>
    mutate(file = map(script, \(s) basename(script_outputs(file.path(repo, s))))) |>
    unnest(file) |>
    mutate(
      kind = str_match(file, "^(table|figure)_([a-z]*[0-9]+[a-z]?)_")[, 2],
      number = str_match(file, "^(table|figure)_([a-z]*[0-9]+[a-z]?)_")[, 3],
      ext = tools::file_ext(file)
    ) |>
    filter(
      (kind == "table" & ext == "csv") | (kind == "figure" & ext == "png")
    ) |>
    mutate(id = str_c(if_else(kind == "table", "tab_", "fig_"), number)) |>
    arrange(id, str_length(file)) |>
    distinct(id, .keep_all = TRUE) |>
    arrange(
      desc(kind),
      str_detect(number, "^[a-z]"),
      str_extract(number, "^[a-z]*"),
      as.integer(str_extract(number, "[0-9]+"))
    ) |>
    mutate(
      label = str_c(if_else(kind == "table", "Table ", "Figure "), str_to_upper(number)),
      description = map_chr(script, \(s) script_description(file.path(repo, s)))
    )
}

# Errata by exhibit ----
# Exhibit ids named in a location string: "Table 5", "Tables 3, 4, 6, 7 and 8", "Appendix
# Table 1", "Figure A2". An appendix exhibit numbered without a letter takes "a", matching
# the maintained scripts' names (table_a1_...).
exhibits_named <- function(text) {
  hits <- str_match_all(
    text,
    "(Appendix |Online Appendix |Supplementary )?(Table|Figure)s? ([A-Z]?[0-9]+(?:(?:,? and |, )[A-Z]?[0-9]+)*)"
  )[[1]]
  if (nrow(hits) == 0) {
    return(character(0))
  }
  pmap(list(hits[, 2], hits[, 3], hits[, 4]), \(appendix, kind, numbers) {
    number <- str_split_1(numbers, ",? and |, ") |> str_to_lower()
    number <- if_else(!is.na(appendix) & str_detect(number, "^[0-9]"), str_c("a", number), number)
    str_c(if_else(kind == "Table", "tab_", "fig_"), number)
  }) |>
    list_c() |>
    unique()
}

errata_notes <- function(repo, repo_id) {
  entries <- read_csv(file.path(repo, "errata_entries.csv"), show_col_types = FALSE)
  claim_locations <- read_csv(
    file.path(repo, "ground_truth", str_c(repo_id, "_ground_truth.csv")),
    show_col_types = FALSE
  ) |>
    select(claim_id, location)
  entries |>
    mutate(
      claims = map(claim_ids, \(ids) if (is.na(ids)) character(0) else str_split_1(ids, "[;,]\\s*")),
      id = map2(location, claims, \(loc, ids) {
        c(
          exhibits_named(loc),
          claim_locations |> filter(claim_id %in% ids) |> pull(location) |> map(exhibits_named) |> list_c()
        ) |>
          unique()
      })
    ) |>
    select(entry, id) |>
    unnest(id) |>
    summarize(entries = list(sort(entry)), .by = id) |>
    mutate(note = map_chr(entries, \(e) {
      str_c(
        if_else(length(e) == 1, "Errata entry ", "Errata entries "),
        str_flatten_comma(e, last = " and "),
        if_else(length(e) == 1, " applies", " apply"),
        " to this exhibit as published; see the errata linked in the abstract."
      )
    }))
}

# Metadata from README.qmd ----
# The subtitle reads "Surnames (Year, Journal): Title" and the Article row carries the DOI.
paper_metadata <- function(repo) {
  readme <- read_lines(file.path(repo, "README.qmd"))
  subtitle <- str_subset(readme, "^subtitle:") |>
    str_remove('^subtitle:\\s*"') |>
    str_remove('"$')
  parts <- str_match(subtitle, "^(.*) \\((\\d{4}), ([^)]*)\\): (.*)$")
  doi <- str_subset(readme, "^\\| Article \\|") |> str_match("\\[([^]]+)\\]") |> (\(m) m[1, 2])()
  dataverse <- read_lines(file.path(repo, "download_original.R")) |>
    str_subset("^dataset_doi <- ") |>
    str_match('"doi:([^"]+)"') |>
    (\(m) m[1, 2])()
  list(
    doi = doi,
    title = parts[1, 5],
    journal = parts[1, 4],
    year = parts[1, 3],
    authors = parts[1, 2] |> str_split_1(",\\s*|\\s+and\\s+") |> str_subset("."),
    source_repository = str_c("https://doi.org/", dataverse)
  )
}

# Dependencies ----
# Every package any script in the run loads, by library() or pkg::. Comments are dropped
# first, as deps.R drops them, because they name retired packages (commarobust) in the
# course of explaining what replaced them.
script_packages <- function(repo, scripts) {
  code <- map(file.path(repo, c(scripts, "maintained/helpers.R")), read_lines) |>
    list_c() |>
    str_remove("#.*$")
  c(
    str_match_all(str_c(code, collapse = "\n"), "library\\(([A-Za-z0-9.]+)\\)")[[1]][, 2],
    str_match_all(str_c(code, collapse = "\n"), "([A-Za-z][A-Za-z0-9.]+)::")[[1]][, 2]
  ) |>
    unique() |>
    setdiff(c("base", "stats", "utils", "tools", "grDevices", "graphics", "methods")) |>
    sort()
}

# replicateEverything reads a bare name as a CRAN package and installs anything else only
# from a declared source, so a package in github_sources is written as a name and github pair.
dependency_entries <- function(packages) {
  map(packages, \(package) {
    if (package %in% names(github_sources)) {
      list(name = package, github = github_sources[[package]])
    } else {
      package
    }
  })
}

# Substantive tests ----
# One tests/substantive/<id>.R for each exhibit and one for the ground_truth step, in the
# form replicateEverything's audit sources: substantive_check_<id>(object) stops when a
# number the article prints does not come back. Every benchmark carries two truths.
# value_published is the article as printed (the ground truth's value_paper at its printed
# digits). value_corrected is the errata's corrected_values entry for the claim where an
# erratum corrects it, and the published value everywhere else. The check uses the
# corrected truth by default; truth = "published" checks the article as printed and fails
# exactly where an erratum applies. A claim enters only if the rewrite reproduces its
# corrected truth today, so every generated test passes on the committed output.

# A number as the page prints it; a value that rounds to zero from below loses its sign.
printed <- function(x, digits) {
  out <- sprintf(str_c("%.", digits, "f"), x)
  if_else(str_detect(out, "^-0\\.?0*$"), str_remove(out, "^-"), out)
}

decimals <- function(value) {
  str_remove(value, "^[^.]*\\.?") |> str_length()
}

claim_truths <- function(repo, repo_id) {
  corrections <- read_csv(file.path(repo, "errata_entries.csv"), col_types = cols(.default = col_character())) |>
    filter(!is.na(claim_ids), !is.na(corrected_values)) |>
    mutate(
      claim_id = str_split(claim_ids, ";\\s*"),
      value_corrected = str_split(corrected_values, ";\\s*")
    )
  stopifnot(lengths(corrections$claim_id) == lengths(corrections$value_corrected))
  corrections <- corrections |>
    select(claim_id, value_corrected) |>
    unnest(c(claim_id, value_corrected))
  read_csv(file.path(repo, "ground_truth", str_c(repo_id, "_ground_truth.csv")), show_col_types = FALSE) |>
    filter(!is.na(value_paper), !is.na(digits), !is.na(value_rewrite)) |>
    left_join(corrections, by = "claim_id") |>
    mutate(
      value_published = printed(value_paper, digits),
      value_corrected = coalesce(value_corrected, value_published)
    ) |>
    filter(printed(value_rewrite, decimals(value_corrected)) == value_corrected) |>
    select(claim_id, location, value_rewrite, value_published, value_corrected)
}

# The numeric cell of an exhibit's CSV that holds the rewrite's value. When several cells
# hold it (two arms that each invited 50), the one whose column name and row labels the
# claim id spells out wins: t1_polarized_invited is the invited cell of the Polarized row.
# A claim whose value the CSV does not hold (a sum, a rescaling, a number from a second
# output file) is left to the ground_truth test.
snake <- function(x) {
  str_to_lower(x) |> str_replace_all("[^a-z0-9]+", "_") |> str_remove_all("^_|_$")
}

locate_claims <- function(truths, values) {
  labels <- values |>
    select(where(\(x) !is.numeric(x))) |>
    mutate(row = row_number(), across(-row, \(x) snake(as.character(x)))) |>
    pivot_longer(-row, values_to = "label") |>
    filter(!is.na(label), label != "") |>
    summarize(labels = list(label), .by = row)
  cells <- names(values)[map_lgl(values, is.numeric)] |>
    map(\(name) tibble(row = seq_len(nrow(values)), column = name, value = values[[name]])) |>
    list_rbind() |>
    left_join(labels, by = "row")
  truths |>
    mutate(cell = map2(claim_id, value_rewrite, \(claim, v) {
      cells |>
        filter(abs(value - v) <= 1e-9 * pmax(1, abs(v))) |>
        mutate(score = str_detect(claim, fixed(snake(column))) +
                 map_int(labels, \(l) sum(str_detect(claim, fixed(l))))) |>
        slice_max(score, n = 1, with_ties = FALSE) |>
        select(row, column)
    })) |>
    unnest(cell)
}

benchmark_rows <- function(benchmarks) {
  quoted <- \(x) str_c('"', x, '"')
  locator <- if ("row" %in% names(benchmarks)) {
    str_c(benchmarks$row, "L, ", quoted(benchmarks$column), ", ")
  } else {
    ""
  }
  str_c(
    "  ", quoted(benchmarks$claim_id), ", ", locator,
    quoted(benchmarks$value_published), ", ", quoted(benchmarks$value_corrected),
    if_else(seq_len(nrow(benchmarks)) < nrow(benchmarks), ",", "")
  )
}

substantive_test <- function(repo_id, id, label, benchmarks, kind) {
  header <- if (kind == "ground_truth") {
    c(
      "# Every number the article prints that the rewrite reproduces, in tables, figures and",
      "# prose alike, looked up by claim_id in the ground truth the ground_truth step returns."
    )
  } else {
    c(
      str_c("# Every number ", label, " prints that its CSV holds and the rewrite reproduces, located by"),
      str_c("# row and column in the CSV the ", id, " step returns", if_else(kind == "figure", " (beside its PNG).", "."))
    )
  }
  columns <- if (kind == "ground_truth") {
    "  ~claim_id, ~value_published, ~value_corrected,"
  } else {
    "  ~claim_id, ~row, ~column, ~value_published, ~value_corrected,"
  }
  values <- switch(
    kind,
    table = "  values <- object",
    figure = '  values <- readr::read_csv(stringr::str_replace(object, "\\\\.png$", ".csv"), show_col_types = FALSE)',
    ground_truth = "  values <- object"
  )
  found <- if (kind == "ground_truth") {
    "  found <- values$value_rewrite[match(benchmarks$claim_id, values$claim_id)]"
  } else {
    "  found <- purrr::map2_dbl(benchmarks$row, benchmarks$column, \\(row, column) values[[column]][[row]])"
  }
  where <- if (kind == "ground_truth") {
    "benchmarks$claim_id"
  } else {
    'stringr::str_c(benchmarks$claim_id, " (row ", benchmarks$row, ", ", benchmarks$column, ")")'
  }
  c(
    str_c("# ", repo_id, "/tests/substantive/", id, ".R"),
    "# Generated by active_maintenance_ci/make_replicate_everything.R from the ground truth and",
    "# errata_entries.csv. Do not edit: rerun the generator.",
    header,
    "# value_published is the article as printed. value_corrected is the errata's value where",
    "# an erratum corrects the number, and the published value otherwise. The check uses the",
    "# corrected truth by default; truth = \"published\" checks the article as printed and fails",
    "# exactly where an erratum applies. A value is compared at the decimals its truth prints.",
    "",
    str_c("benchmarks_", id, " <- tibble::tribble("),
    columns,
    benchmark_rows(benchmarks),
    ")",
    "",
    str_c("substantive_check_", id, " <- function(object, truth = c(\"corrected\", \"published\")) {"),
    "  truth <- match.arg(truth)",
    str_c("  benchmarks <- benchmarks_", id),
    values,
    found,
    '  expected <- benchmarks[[stringr::str_c("value_", truth)]]',
    '  digits <- stringr::str_length(stringr::str_remove(expected, "^[^.]*\\\\.?"))',
    '  got <- sprintf(stringr::str_c("%.", digits, "f"), found)',
    '  got <- stringr::str_replace(got, "^-(0\\\\.?0*)$", "\\\\1")',
    "  wrong <- which(is.na(found) | got != expected)",
    "  if (length(wrong) > 0) {",
    "    stop(",
    '      "Published benchmark check failed against the ", truth, " truth:\\n",',
    str_c('      stringr::str_c(" - ", ', where, '[wrong], ": expected ", expected[wrong], ", got ", got[wrong], collapse = "\\n"),'),
    "      call. = FALSE",
    "    )",
    "  }",
    "  invisible(TRUE)",
    "}"
  )
}

substantive_tests <- function(repo, repo_id, exhibits) {
  truths <- claim_truths(repo, repo_id)
  exhibit_claims <- truths |>
    mutate(id = map(location, exhibits_named)) |>
    unnest(id)
  exhibit_tests <- exhibits |>
    mutate(csv = file.path(repo, "maintained", "output", str_replace(file, "\\.png$", ".csv"))) |>
    filter(file.exists(csv)) |>
    mutate(benchmarks = map2(id, csv, \(exhibit, path) {
      exhibit_claims |>
        filter(id == exhibit) |>
        locate_claims(read_csv(path, show_col_types = FALSE))
    })) |>
    filter(map_int(benchmarks, nrow) > 0)
  c(
    pmap(list(exhibit_tests$id, exhibit_tests$label, exhibit_tests$benchmarks, exhibit_tests$kind), \(id, label, benchmarks, kind) {
      substantive_test(repo_id, id, label, benchmarks, kind)
    }) |>
      set_names(str_c("tests/substantive/", exhibit_tests$id, ".R")),
    list("tests/substantive/ground_truth.R" = substantive_test(repo_id, "ground_truth", NA, truths, "ground_truth"))
  )
}

# steps.R ----
steps_r <- function(repo_id, deposit_scripts, exhibits) {
  deposit_calls <- str_c('  run_in_repo("', deposit_scripts, '")')
  exhibit_defs <- exhibits |>
    mutate(
      returned = if_else(
        kind == "table",
        str_c('  read_csv(file.path(repo_root(), "maintained", "output", "', file, '"), show_col_types = FALSE)'),
        str_c('  file.path(repo_root(), "maintained", "output", "', file, '")')
      ),
      def = str_c(
        "make_", id, " <- function() {\n",
        '  run_in_repo("', script, '")\n',
        returned, "\n",
        "}\n"
      )
    ) |>
    pull(def)
  c(
    str_c("# ", repo_id, "/replicate_everything/steps.R"),
    "# Generated by active_maintenance_ci/make_replicate_everything.R from run_all.R. Do not edit:",
    "# rerun the generator. Each make_<id>() runs the maintained script that writes the exhibit,",
    "# exactly as run_all.R does, and returns what it wrote.",
    "",
    "library(tidyverse)",
    "",
    "# Locating the repo ----",
    "# replicateEverything sets REPLICATE_STUDY_ROOT before calling a step; a session started",
    "# inside the repo works without it.",
    "repo_root <- function() {",
    '  Sys.getenv("REPLICATE_STUDY_ROOT", unset = getwd())',
    "}",
    "",
    "# Running a script as run_all.R does ----",
    "# here::i_am() resets here's root to this repo whatever the session's working directory was",
    "# when here was loaded, so here::here() inside the script resolves where run_all.R expects.",
    "# The figure PDFs then get their timestamps blanked, as run_all.R does at its end, so a",
    "# run here leaves the committed tree byte-identical.",
    "run_in_repo <- function(script) {",
    "  old <- setwd(repo_root())",
    "  on.exit(setwd(old), add = TRUE)",
    '  here::i_am("run_all.R")',
    "  env <- new.env(parent = globalenv())",
    "  source(here::here(script), local = env)",
    '  if (exists("blank_pdf_timestamps", envir = env)) {',
    "    walk(",
    '      list.files(here::here("maintained", "output"), pattern = "\\\\.pdf$", full.names = TRUE),',
    '      get("blank_pdf_timestamps", envir = env)',
    "    )",
    "  }",
    "  invisible(script)",
    "}",
    "",
    "# Deposit ----",
    "# original/ is gitignored, so a fresh clone holds none of these files. The deposit step",
    "# records what it verified in outputs/deposit.csv, which is tracked: that file is the output",
    "# every later step's parent check finds.",
    "make_deposit <- function() {",
    deposit_calls,
    '  verified <- read_csv(file.path(repo_root(), "original_manifest.csv"), show_col_types = FALSE) |>',
    '    transmute(file, bytes, md5 = unname(tools::md5sum(file.path(repo_root(), "original", file))))',
    '  write_csv(verified, file.path(repo_root(), "outputs", "deposit.csv"))',
    "  verified",
    "}",
    "",
    "# Exhibits ----",
    exhibit_defs,
    "# Ground truth ----",
    "make_ground_truth <- function() {",
    '  run_in_repo("ground_truth/build_ground_truth.R")',
    str_c('  read_csv(file.path(repo_root(), "ground_truth", "', repo_id, '_ground_truth.csv"), show_col_types = FALSE)'),
    "}"
  )
}

# replication.yml ----
replication_yaml <- function(repo, repo_id, slug, meta, deposit_scripts, exhibits, packages) {
  manifest <- read_csv(file.path(repo, "original_manifest.csv"), show_col_types = FALSE)
  deposit_step <- list(
    id = "deposit",
    type = "transform",
    label = "Deposit",
    description = "Verify every file of the deposited archive against its checksum",
    code = "replicate_everything/steps.R",
    outputs = list("outputs/deposit.csv")
  )
  # replicateEverything fetches these before it checks any step's parents, so a fresh clone
  # can run an exhibit directly; the deposit step then verifies what it fetched.
  dataverse <- list(
    doi = meta$source_repository,
    server = "dataverse.harvard.edu",
    files = pmap(manifest, \(file, dataverse_file_id, ...) {
      list(path = str_c("original/", file), id = as.integer(dataverse_file_id), original = TRUE)
    })
  )
  notes <- errata_notes(repo, repo_id)
  exhibit_steps <- exhibits |>
    left_join(select(notes, id, note), by = "id") |>
    pmap(\(id, kind, label, description, note, ...) {
      list(
        id = id,
        type = kind,
        label = label,
        description = if (is.na(note)) description else str_c(description, " ", note),
        parents = list("deposit"),
        code = "replicate_everything/steps.R",
        outputs = list(str_c("outputs/", id, if_else(kind == "table", ".html", ".png")))
      )
    })
  ground_truth_step <- list(
    id = "ground_truth",
    type = "transform",
    label = "Ground truth",
    description = "Compare every published number with the deposit rerun and the maintained rewrite; halt on a gate failure",
    parents = as.list(exhibits$id),
    code = "replicate_everything/steps.R"
  )
  list(
    paper = list(
      doi = meta$doi,
      title = meta$title,
      journal = meta$journal,
      year = meta$year,
      authors = as.list(meta$authors),
      source_repository = meta$source_repository,
      study_url = str_c("https://github.com/", slug),
      abstract = str_c(
        "Maintained reproduction. Every table and figure here is rerun from the deposited data ",
        "by the maintained rewrite, and the ground_truth step compares every number the article ",
        "prints with the deposit's own code and with the rewrite. The exhibits are the rewrite's ",
        "output, not facsimiles of the published ones. Corrections to the published article are ",
        "listed in ",
        "https://github.com/", slug, "/blob/main/", repo_id, "_errata.pdf"
      ),
      dependencies = dependency_entries(packages)
    ),
    maintainer = list(name = "Alexander Coppock", email = "alex.coppock@northwestern.edu"),
    collections = list("Alex Coppock's papers"),
    repo = slug,
    languages = list("r"),
    dataverse = dataverse,
    steps = c(list(deposit_step), exhibit_steps, list(ground_truth_step))
  )
}

# Main ----
# The adapter's files as text, keyed by their path in the repo: replication.yml, steps.R and
# the substantive tests.
adapter_files <- function(repo) {
  repo <- normalizePath(repo)
  origin <- system2("git", c("-C", repo, "remote", "get-url", "origin"), stdout = TRUE)
  slug <- str_match(origin, "github\\.com[:/](.+?)(\\.git)?$")[1, 2]
  # The id comes from the remote, not the directory: CI checks every repo out as `repo`.
  repo_id <- basename(slug)
  scripts <- sourced_scripts(repo)
  deposit_scripts <- scripts[!str_detect(scripts, "/")] |> unique()
  exhibits <- exhibit_rows(repo, scripts)
  meta <- paper_metadata(repo)
  packages <- script_packages(repo, scripts)
  yml <- replication_yaml(repo, repo_id, slug, meta, deposit_scripts, exhibits, packages)
  files <- list(
    "replication.yml" = c(
      "# Generated by active_maintenance_ci/make_replicate_everything.R from run_all.R.",
      "# Do not edit: rerun the generator.",
      as.yaml(yml, indent.mapping.sequence = TRUE)
    ),
    "replicate_everything/steps.R" = steps_r(repo_id, deposit_scripts, exhibits)
  )
  c(files, substantive_tests(repo, repo_id, exhibits))
}

write_adapter <- function(repo) {
  files <- adapter_files(repo)
  walk(unique(dirname(file.path(repo, names(files)))), \(dir) dir.create(dir, recursive = TRUE, showWarnings = FALSE))
  iwalk(files, \(lines, path) write_lines(lines, file.path(repo, path)))
  yml_lines <- str_split_1(str_c(files[["replication.yml"]], collapse = "\n"), "\n")
  ids <- str_subset(str_match(yml_lines, "^\\s*- id: (.*)$")[, 2], "^(tab|fig)_")
  print(str_c(basename(repo), ": ", length(ids), " exhibits (", str_c(ids, collapse = ", "), ")"))
}

# TRUE when every committed file matches what the generator would write now.
adapter_current <- function(repo) {
  files <- adapter_files(repo)
  current <- imap_lgl(files, \(lines, path) {
    committed <- file.path(repo, path)
    file.exists(committed) && identical(read_lines(committed), str_split_1(str_c(lines, collapse = "\n"), "\n"))
  })
  walk(names(current)[!current], \(path) print(str_c(basename(repo), ": ", path, " is stale; rerun the generator")))
  all(current)
}

args <- commandArgs(trailingOnly = TRUE)
if ("--check" %in% args) {
  current <- map_lgl(setdiff(args, "--check"), adapter_current)
  quit(status = if (all(current)) 0 else 1)
}
walk(args, write_adapter)
