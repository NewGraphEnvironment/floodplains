# Dependency install/load for the floodplains pipeline.
# Install runs only when update_packages is TRUE (set by the caller / runner); otherwise load.

# ensure a CRAN mirror is set (a bare Rscript has repos = "@CRAN@")
if (identical(getOption("repos")[["CRAN"]], "@CRAN@") ||
      is.null(getOption("repos")[["CRAN"]])) {
  options(repos = c(CRAN = "https://cloud.r-project.org"))
}

if (!requireNamespace("pak", quietly = TRUE)) install.packages("pak")

pkgs_cran <- c(
  "sf", "terra", "stars",          # spatial (terra >= 1.8-10 for drift's transition patches fix)
  "DBI", "RPostgres",              # fwapg
  "here", "fs", "yaml", "jsonlite", "digest",  # utils + config (jsonlite/digest: provenance, #33)
  "curl",                          # HEAD of the DEM source for the step-2 DEM cache key (#122)
  "png", "jpeg",                   # model labeller: compare the image an agent saw with its sheet (#145)
  "dplyr", "readr", "stringr"
)

pkgs_gh <- c(
  "newgraphenvironment/link",      # network extraction (>= 0.44.0 access fix)
  "newgraphenvironment/flooded",   # VCA floodplain delineation (>= 0.7.0: pinned DEM grid and datum step,
                                   #   #117, flooded#67; 02 asserts this floor; needs terra >= 1.9-25).
                                   #   The habitat join needs fl_valley_join(), released after 0.7.2
                                   #   (flooded#83); fp_habitat_join.R asserts it
  "newgraphenvironment/drift",     # STAC LULC classify + transition (>= 0.10.0: paged STAC fetch, #81; fp_lulc asserts this floor;
                                   #   >= 0.19.0 for dft_accuracy_*, >= 0.20.0 for aggregation = "count" in
                                   #   scripts/landcover_accuracy/, #93, drift#92; >= 0.24.0 for dft_wayback_*
                                   #   in wayback_coverage-area.R, #145, which asserts it)
  "newgraphenvironment/fresh"      # falls.csv + parameter CSVs (link engine)
)

# scripts/landcover_accuracy/ (#93) -- installed, NOT attached: the pipeline never needs them, and
# attaching the project builder on every run would put its exports on the search path for nothing.
pkgs_accuracy <- c(
  "tidyhydat", "tidyr", "rstac",   # drought ranking (HYDAT), window item cross-check
  "newgraphenvironment/rfp"        # QGIS review project
)

if (exists("update_packages") && isTRUE(update_packages)) {
  lapply(c(pkgs_cran, pkgs_gh, pkgs_accuracy), pak::pkg_install, ask = FALSE)
}

pkgs_ld <- c(pkgs_cran, basename(pkgs_gh) |> stringr::str_remove("@.*"))
invisible(lapply(pkgs_ld, require, character.only = TRUE))
