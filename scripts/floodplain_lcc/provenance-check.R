#!/usr/bin/env Rscript
#
# provenance-check.R  —  the control that makes #33's inputs/run split a RULE and not a convention.
#
# Usage:
#   Rscript scripts/floodplain_lcc/provenance-check.R [area]
#
# Runs entirely OFFLINE against synthetic fixtures. Pass an area to additionally check that area's
# real data/<area>/provenance.json. Exits non-zero on any failure.
#
# Five properties, and each one is proven able to FAIL before it is trusted -- a guard nobody has
# seen go red is decoration, and reading it will not tell you which kind you have. Every check
# below is run twice: once against input that must pass, once against input built to break it.
#
#   1. DETERMINISM     `inputs` serializes identically across two writes with identical content
#   2. SPLIT           `inputs` carries no run-event field; the two key sets are disjoint
#   3. DECLARED KEYS   every field is PRESENT, null where absent -- an absolute assertion, not a
#                      cross-section consistency check. A uniform loss (every section dropping the
#                      same key) has no variance, so a consistency validator passes loudest
#                      exactly when the whole file is wrong the same way.
#   4. NO CREDENTIALS  no SAS token anywhere. drift hands us items_sign()ed, so every asset href
#                      carries `?st=...&se=...&sig=...`. Ids only.
#   5. COVERAGE        item_ids_complete present, and every recorded year has >= 1 id

suppressWarnings(suppressMessages({
  library(jsonlite)
  library(yaml)
}))
local({
  d <- dirname(sub("^--file=", "", grep("^--file=", commandArgs(FALSE), value = TRUE)[1]))
  source(file.path(d, "fp_provenance.R"))
  source(file.path(d, "fp_region.R"))     # FP_SPECIES_WHOLE, the whole-network token (#104)
  source(file.path(d, "fp_dem.R"))        # FP_DEM_CACHE_RECORD, what run$dem_cache carries (#122)
  # fp_rast_strip_tags / fp_rast_stray_tags (#83). Rooted on this script's own path for the same
  # worktree reason as fp_root below, not on here::here().
  source(file.path(d, "..", "fp_raster.R"))
})

# Root every path on THIS SCRIPT's own location, never on the working directory. This is a
# DELIBERATE divergence from the here::here() the rest of the repo uses, and the reason is the
# worktree-per-session convention: here::here() answers from the CWD's project root, so invoking
# one checkout's guard from inside another silently verifies the OTHER tree's provenance.json and
# passes, while the run you meant to check is never looked at. The script's own path is the one
# thing that cannot move out from under it. Measured: from /tmp, here::here() resolved to /tmp and
# the guard reported a missing file -- which reads as "that area has no provenance", not as "you
# are in the wrong place". The resolved root is printed below so a wrong-tree invocation is
# visible rather than silent.
fp_root <- local({
  f <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(f)) normalizePath(file.path(dirname(sub("^--file=", "", f[1])), "..", ".."),
                               mustWork = FALSE) else here::here()
})

FAILS <- 0L
ok   <- function(msg) cat("  ok   ", msg, "\n")
bad  <- function(msg) { FAILS <<- FAILS + 1L; cat("  FAIL ", msg, "\n") }
check <- function(cond, msg) if (isTRUE(cond)) ok(msg) else bad(msg)

# Run-event fields. Anything named here is forbidden inside `inputs`: a timestamp in the stable
# half re-introduces exactly the churn #45 removed from the GeoPackage, by hand this time and
# harder to spot because it looks like provenance rather than an artefact.
RUN_FIELDS <- c("datetime_utc", "run_date", "elapsed", "host", "operator", "run_id")

# Declared keys ONE LEVEL UP, at the body. Until #65 there was no check here at all -- viol_keys
# whitelists `inputs` and nothing whitelists `inputs`'s SIBLINGS. That gap is how defect #1
# happened: `link_log` sits beside `inputs`, outside the hash and outside every property, and a
# live file was measured carrying 30 columns in it including `host` and `run_id` -- two members of
# RUN_FIELDS, invisible to the run-field guard because that guard reads names(inputs). Adding
# `outputs` as a third unguarded sibling would ratify the pattern, so close it in the same change.
KEYS_BODY <- c("inputs", "inputs_hash", "outputs", "outputs_hash", "run",
               "link_log", "link_log_note", unlist(FP_PROV_SIBLINGS))

# The composition table's record (#108): a SIBLING inside landcover[<scenario>] (fp_prov_set_sibling),
# never a top-level section -- stac_floodplains_bc refuses an unknown top-level key. Its own
# inputs/outputs pair, whitelisted the same way, and checked by viol_composition below.
KEYS_COMPOSITION_INPUTS  <- c("change_interval", "floodplain_layer", "floodplain_outputs_hash",
                              "classified_content_sha256",
                              "transition_content_sha256", "membership", "population", "overlays")
KEYS_COMPOSITION_OUTPUTS <- c("layer", "rows", "footprint_cells", "table_content_sha256")

# The habitat table's record (#104): a SIBLING inside network[<all><order>], written by step 1 in
# whole-network mode only. Checked by viol_habitat below, and reconciled against the gpkg in 7c.
KEYS_HABITAT_INPUTS  <- c("model", "read_schema", "watershed_group", "species", "fwapg_sha",
                          "fwapg_sha_source", "fwa_content_sha256")
KEYS_HABITAT_OUTPUTS <- c("layer", "rows", "table_content_sha256")

# The closed vocabulary fp_pkg_stamp() may report (#65). It used to interpolate the checkout PATH
# and the checkout VERSION into this string, inside hashed `inputs` -- measured live in
# data/neexdzii, and measured DIFFERING between two machines under #63 while every substantive field
# matched. A free-text field in the byte-stable half makes the cross-machine criterion unreadable.
SHA_SOURCES <- c("env", "RemoteSha", "git", "unresolved", "unresolved_version_mismatch")

# Declared keys for `run$toolchain`. The raster toolchain is the one thing #64 adds and the ONLY
# provenance field with no drift protection: the producer/guard drift check (§6) parses the
# `inputs = ...` argument of fp_prov_set and never looks at `run`, and viol_split only requires that
# `run` carry datetime_utc. So an edit dropping `toolchain = fp_toolchain()` would be silent and the
# record would quietly return to the state #64 calls undiagnosable. Sections that write rasters must
# carry it, populated -- an all-NA toolchain is the same absence wearing a key.
KEYS_TOOLCHAIN         <- c("terra", "sf", "gdal", "geos", "proj")
# terra's own GDAL and PROJ (#117): the pair that actually warps the DEM, where `gdal`/`proj` above
# are sf's. Forward-only, so required by DATE rather than everywhere -- every record written before
# #117 lacks them, and failing those would turn every existing area red for a field no step had
# written yet. Required for a record whose STEP ran at or after the cutover; the step time is the
# first repair's previous_datetime_utc when there are repairs, because an in-place repair moves
# datetime_utc without re-running the step (#126) and must not make an old record look new.
KEYS_TOOLCHAIN_TERRA   <- c("gdal_terra", "proj_terra")
TOOLCHAIN_TERRA_SINCE  <- "2026-10-13T22:00:00Z"
SECTIONS_WITH_RASTERS  <- c("floodplain", "landcover")
# The DEM cache (#122): `inputs$dem_source` and `run$dem_cache`. Forward-only, so not required of an
# entry written by pre-#122 code. That code is identified by the RESOLVER STRING it wrote, not by a
# date: a wall-clock cutover would turn red any entry written after it by code that predates #122 (main
# before the merge, a machine that has not pulled), and the string is exactly what that code writes.
# An entry with any other resolver, or none, must carry both.
KEYS_FLOODPLAIN_SINCE_DEM_CACHE <- "dem_source"
DEM_RESOLVER_PRE_CACHE <- "flooded::fl_dem_aoi(source = NULL) default"
TOOLCHAIN_FIXTURE      <- list(terra = "1.9.34", sf = "1.1.2", gdal = "3.8.5",
                               geos = "3.12.1", proj = "9.3.1")

# Declared key sets. Present-with-null beats omitted: an absent key reads as "not implemented",
# a null one reads as "we looked and there was not one", and only the second is true.
KEYS_NETWORK_INPUTS <- c("watershed_group", "species", "min_order", "network_source",
                         "read_schema", "subset", "link_config_name", "link_config_name_source",
                         "network_content_sha256", "link", "fresh")
KEYS_LINK_LOG       <- c("run_uid", "config_hash", "config_name", "link_sha", "link_dirty",
                         "fwapg_sha", "bcfp_model_version", "bcfp_pin_source", "date_start",
                         "date_end")

# Declared keys for the `outputs` blocks (#65). Sections absent from this list are declared to write
# no outputs, and viol_keys reports one that appears anyway -- so the whitelist works in both
# directions the way the `inputs` one does.
KEYS_NETWORK_OUTPUTS    <- c("streams_layer", "streams_content_sha256", "n_segments")
KEYS_FLOODPLAIN_OUTPUTS <- c("floodplain_raster", "floodplain_content_sha256", "valley_cells")
KEYS_LANDCOVER_OUTPUTS  <- c("transition_raster", "transition_content_sha256",
                             "transition_patches")

# Sections absent from this list are declared to write NO outputs, and viol_keys reports a block
# that appears anyway -- so the whitelist works in both directions, like the `inputs` one. A
# top-level constant rather than a local, so the "a section that declares none" test can move the
# SCOPE (the thing that grants the exemption) instead of relying on a section that happens to have
# no outputs yet -- which stops being a test the moment that section gains one.
KEYS_OUTPUTS_BY_SECTION <- list(network = KEYS_NETWORK_OUTPUTS,
                                floodplain = KEYS_FLOODPLAIN_OUTPUTS,
                                landcover = KEYS_LANDCOVER_OUTPUTS)

# Which sections write an `outputs` block, as a JUDGEMENT, stated. Paired with a derivation from the
# producers in section 6 and asserted setequal, mirroring SECTIONS_WITH_RASTERS. Derived alone would
# go empty and silent the moment a producer dropped the block; declared alone would drift.
# Read from fp_provenance.R, not re-declared: provenance_ab-compare.R needs the same list and a
# second copy would be a literal pinned to nothing. Section 6 asserts it against the producers.
SECTIONS_WITH_OUTPUTS <- FP_SECTIONS_WITH_OUTPUTS

# The link config bundle 01 BUILDS with. Pinned to 01's own lnk_config() literal in section 6, which
# is the only EXTERNAL reference available for the BUILD branch -- comparing the recorded
# link_config_name against the log row it was assigned from could not disagree.
LNK_BUILD_CONFIG_EXPECTED <- "default"
KEYS_FLOODPLAIN     <- c("wsg", "species", "scenario", "flood_factor", "slope_threshold",
                         "max_width", "cost_threshold", "size_threshold", "hole_threshold",
                         "anchor_order", "dem_resolver", "dem_source", "dem_crs_epsg", "dem_res_m", "dem_ncell",
                         "dem_content_sha256",
                         "dem_buffer_m", "attribute_by", "subbasin_source", "crs_epsg",
                         "network_layer", "flooded")
KEYS_LANDCOVER      <- c("source", "stac_url", "collection", "asset", "res", "crs", "dt",
                         "aggregation", "resampling", "tile_size", "years", "change_interval",
                         "patch_area_min_m2", "item_ids", "item_hash", "item_ids_complete",
                         "classified_content_sha256", "floodplain_layer", "drift")

# --- Property implementations ------------------------------------------------------------------
# Each takes a parsed provenance list and returns a character vector of problems (empty = pass), so
# the same function serves both the must-pass and the must-fail exercise below.

# NOTE ON `[[` vs `$` THROUGHOUT THIS FILE. `$` on a list does PARTIAL MATCHING, so
# `body$link_log` silently resolves to `link_log_note` when only the note is present, and
# `inp$item_ids` resolves to `item_ids_complete` when only the flag is present. Both were live
# here and the first cost a confusing failure three checks away from its cause. Every read of a
# parsed-JSON body below uses `[[`, which matches exactly.
prov_sections <- function(prov) {
  out <- list()
  for (s in c("network", "floodplain", "landcover")) {
    for (k in names(prov[[s]] %||% list())) {
      out[[length(out) + 1L]] <- list(section = s, key = k, body = prov[[s]][[k]])
    }
  }
  out
}

# When the STEP behind an entry ran: datetime_utc, unless an in-place repair moved it, in which
# case the first repair carries the step's own time (#126). "" sorts before every ISO stamp, so an
# entry with no time at all is treated as old here -- viol_split's own "no datetime_utc" arm is
# what reports that absence.
prov_step_time <- function(body) {
  r <- body[["run"]]
  # length() first: `list()[[1]]` is an error, where `NULL[[1]]` is NULL.
  prev <- if (length(r[["repairs"]])) r[["repairs"]][[1]][["previous_datetime_utc"]]
  as.character(prev %||% r[["datetime_utc"]] %||% "")
}

viol_split <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    inp <- names(e$body[["inputs"]] %||% list())
    run <- names(e$body[["run"]] %||% list())
    tc  <- e$body[["run"]][["toolchain"]]
    tc_problem <- if (e$section %in% SECTIONS_WITH_RASTERS) {
      if (is.null(tc)) sprintf("%s[%s] run has no toolchain block (terra/sf/gdal)", e$section, e$key)
      else if (length(setdiff(KEYS_TOOLCHAIN, names(tc))))
        sprintf("%s[%s] run$toolchain missing: %s", e$section, e$key,
                paste(setdiff(KEYS_TOOLCHAIN, names(tc)), collapse = ", "))
      else if (all(vapply(tc[KEYS_TOOLCHAIN], function(x) is.null(x) || is.na(x[1]), logical(1))))
        sprintf("%s[%s] run$toolchain is entirely NA -- the absence this field exists to remove",
                e$section, e$key)
      else if (prov_step_time(e$body) >= TOOLCHAIN_TERRA_SINCE &&
               length(setdiff(KEYS_TOOLCHAIN_TERRA, names(tc))))
        sprintf("%s[%s] run$toolchain missing terra's %s (step ran after #117's cutover %s)",
                e$section, e$key, paste(setdiff(KEYS_TOOLCHAIN_TERRA, names(tc)), collapse = ", "),
                TOOLCHAIN_TERRA_SINCE)
      # Present but null/NA is the same absence wearing a key: fp_toolchain()'s tpick() returns NA
      # when terra::gdal() errors, and the all-NA arm above reads only the original five.
      else if (prov_step_time(e$body) >= TOOLCHAIN_TERRA_SINCE &&
               any(vapply(tc[KEYS_TOOLCHAIN_TERRA], function(x) is.null(x) || is.na(x[1]), logical(1))))
        sprintf("%s[%s] run$toolchain carries terra's GDAL/PROJ as NA (step ran after #117's cutover)",
                e$section, e$key)
    }
    # ABSOLUTE assertion first. An intersection test alone passes when `run` is absent, empty or
    # renamed -- a section that lost its whole run block is exactly the defect this check is for,
    # and set arithmetic on nothing is silent about it.
    out <- names(e$body[["outputs"]] %||% list())
    # FOUR arms, not one. `outputs` must not overlap `inputs` (which would fold an answer into the
    # ingredients question), must not overlap `run`, must not carry a run-event field (a timestamp
    # in `outputs` churns outputs_hash every run and the A/B then fails for a reason nobody can
    # read), and must be accompanied by its hash in BOTH directions -- a hash with no block is as
    # broken as a block with no hash, and only one of those is the obvious one.
    out_problem <- c(
      if (length(out) && is.null(e$body[["outputs_hash"]]))
        sprintf("%s[%s] has an `outputs` block but no outputs_hash", e$section, e$key),
      if (!length(out) && !is.null(e$body[["outputs_hash"]]))
        sprintf("%s[%s] has an outputs_hash with no `outputs` block", e$section, e$key),
      if (length(intersect(out, RUN_FIELDS)))
        sprintf("%s[%s].outputs carries run-event field(s): %s", e$section, e$key,
                paste(intersect(out, RUN_FIELDS), collapse = ", ")),
      if (length(intersect(out, inp)))
        sprintf("%s[%s] inputs/outputs key sets overlap: %s", e$section, e$key,
                paste(intersect(out, inp), collapse = ", ")),
      if (length(intersect(out, run)))
        sprintf("%s[%s] outputs/run key sets overlap: %s", e$section, e$key,
                paste(intersect(out, run), collapse = ", ")))
    c(if (!length(run)) sprintf("%s[%s] has no `run` block", e$section, e$key),
      if (length(run) && !"datetime_utc" %in% run)
        sprintf("%s[%s].run has no datetime_utc", e$section, e$key),
      if (!length(inp)) sprintf("%s[%s] has no `inputs` block", e$section, e$key),
      if (is.null(e$body[["inputs_hash"]])) sprintf("%s[%s] has no inputs_hash", e$section, e$key),
      if (length(intersect(inp, RUN_FIELDS)))
        sprintf("%s[%s].inputs carries run-event field(s): %s", e$section, e$key,
                paste(intersect(inp, RUN_FIELDS), collapse = ", ")),
      if (length(intersect(inp, run)))
        sprintf("%s[%s] inputs/run key sets overlap: %s", e$section, e$key,
                paste(intersect(inp, run), collapse = ", ")),
      out_problem, tc_problem)
  }))
}

# The composition sibling (#108). Allowed only where FP_PROV_SIBLINGS declares it; declared keys in
# both halves; hashes and a run block present; and -- the arm with an EXTERNAL reference -- its
# recorded raster digests equal the ones its own landcover entry vouches for. That is the
# stale-composition detector: step 3 re-runs and rewrites the rasters, the composition does not
# follow (DB down, a crash after the landcover record), and the old table describes rasters that no
# longer exist while every shape check passes.
viol_composition <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    fp_rec <- prov[["floodplain"]][[e$key]][["outputs_hash"]]
    cp <- e$body[["composition"]]
    if (is.null(cp)) return(NULL)
    if (!"composition" %in% FP_PROV_SIBLINGS[[e$section]])
      return(sprintf("%s[%s] carries a `composition` block; only landcover may", e$section, e$key))
    ci <- names(cp[["inputs"]] %||% list()); co <- names(cp[["outputs"]] %||% list())
    lc_cls <- e$body[["inputs"]][["classified_content_sha256"]] %||% list()
    cp_cls <- cp[["inputs"]][["classified_content_sha256"]] %||% list()
    c(if (length(setdiff(KEYS_COMPOSITION_INPUTS, ci)))
        sprintf("%s[%s].composition.inputs missing: %s", e$section, e$key,
                paste(setdiff(KEYS_COMPOSITION_INPUTS, ci), collapse = ", ")),
      if (length(setdiff(ci, KEYS_COMPOSITION_INPUTS)))
        sprintf("%s[%s].composition.inputs has UNDECLARED key(s): %s", e$section, e$key,
                paste(setdiff(ci, KEYS_COMPOSITION_INPUTS), collapse = ", ")),
      if (length(setdiff(KEYS_COMPOSITION_OUTPUTS, co)) || length(setdiff(co, KEYS_COMPOSITION_OUTPUTS)))
        sprintf("%s[%s].composition.outputs key set is not {%s}", e$section, e$key,
                paste(KEYS_COMPOSITION_OUTPUTS, collapse = ", ")),
      if (is.null(cp[["inputs_hash"]]) || is.null(cp[["outputs_hash"]]))
        sprintf("%s[%s].composition is missing inputs_hash/outputs_hash", e$section, e$key),
      if (is.null(cp[["run"]][["datetime_utc"]]))
        sprintf("%s[%s].composition.run has no datetime_utc", e$section, e$key),
      if (length(intersect(ci, RUN_FIELDS)))
        sprintf("%s[%s].composition.inputs carries run-event field(s)", e$section, e$key),
      if (!length(cp_cls) || is.null(names(cp_cls)) ||
          !identical(unlist(cp_cls), unlist(lc_cls[names(cp_cls)])))
        sprintf("%s[%s].composition is STALE: its classified digests are not the ones landcover records",
                e$section, e$key),
      if (!identical(sort(as.integer(unlist(cp[["inputs"]][["change_interval"]]))),
                     sort(as.integer(unlist(e$body[["inputs"]][["change_interval"]])))))
        sprintf("%s[%s].composition is STALE: its change_interval is not the one landcover records",
                e$section, e$key),
      if (!identical(cp[["inputs"]][["transition_content_sha256"]],
                     e$body[["outputs"]][["transition_content_sha256"]]))
        sprintf("%s[%s].composition is STALE: its transition digest is not the one landcover records",
                e$section, e$key),
      # in_floodplain is rasterised from floodplain.gpkg at composition time; a step 2 re-run since
      # then moves the floodplain record, and the shares no longer describe the masked rasters.
      if (!is.null(fp_rec) && !identical(cp[["inputs"]][["floodplain_outputs_hash"]], fp_rec))
        sprintf("%s[%s].composition is STALE: its floodplain is not the one the floodplain section records",
                e$section, e$key))
  }))
}

# The habitat sibling (#104). Network-only, and only on a whole-network entry (`all<order>`): a species
# entry carrying one would publish a habitat table its floodplain was not delineated to be joined
# with. Declared keys in both halves, hashes and a run block present, and -- the arm with an external
# reference -- its schema and group are the ones its own network entry read.
viol_habitat <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    hb <- e$body[["habitat"]]
    whole_key <- grepl(paste0("^", FP_SPECIES_WHOLE, "[0-9]+$"), e$key)
    if (is.null(hb)) {
      if (identical(e$section, "network") && whole_key)
        return(sprintf("network[%s] is a whole-network entry with no habitat record (re-run step 1)", e$key))
      return(NULL)
    }
    if (!"habitat" %in% FP_PROV_SIBLINGS[[e$section]])
      return(sprintf("%s[%s] carries a `habitat` block; only network may", e$section, e$key))
    if (!whole_key)
      return(sprintf("%s[%s] carries a `habitat` block but is not a whole-network entry (%s<order>)",
                     e$section, e$key, FP_SPECIES_WHOLE))
    hi <- names(hb[["inputs"]] %||% list()); ho <- names(hb[["outputs"]] %||% list())
    c(if (length(setdiff(KEYS_HABITAT_INPUTS, hi)))
        sprintf("%s[%s].habitat.inputs missing: %s", e$section, e$key,
                paste(setdiff(KEYS_HABITAT_INPUTS, hi), collapse = ", ")),
      if (length(setdiff(hi, KEYS_HABITAT_INPUTS)))
        sprintf("%s[%s].habitat.inputs has UNDECLARED key(s): %s", e$section, e$key,
                paste(setdiff(hi, KEYS_HABITAT_INPUTS), collapse = ", ")),
      if (length(setdiff(KEYS_HABITAT_OUTPUTS, ho)) || length(setdiff(ho, KEYS_HABITAT_OUTPUTS)))
        sprintf("%s[%s].habitat.outputs key set is not {%s}", e$section, e$key,
                paste(KEYS_HABITAT_OUTPUTS, collapse = ", ")),
      if (is.null(hb[["inputs_hash"]]) || is.null(hb[["outputs_hash"]]))
        sprintf("%s[%s].habitat is missing inputs_hash/outputs_hash", e$section, e$key),
      if (is.null(hb[["run"]][["datetime_utc"]]))
        sprintf("%s[%s].habitat.run has no datetime_utc", e$section, e$key),
      if (length(intersect(hi, RUN_FIELDS)))
        sprintf("%s[%s].habitat.inputs carries run-event field(s)", e$section, e$key),
      if (!isTRUE(as.character(hb[["inputs"]][["fwapg_sha_source"]]) %in% c("link_log", "unresolved")))
        sprintf("%s[%s].habitat.inputs.fwapg_sha_source is not one of {link_log, unresolved}",
                e$section, e$key),
      if (!identical(hb[["inputs"]][["read_schema"]], e$body[["inputs"]][["read_schema"]]) ||
          !identical(hb[["inputs"]][["watershed_group"]], e$body[["inputs"]][["watershed_group"]]))
        sprintf("%s[%s].habitat was read from another schema or group than its network",
                e$section, e$key))
  }))
}

# The body-level whitelist. Same reasoning as viol_keys' undeclared-key arm, one level up: a
# denylist for "fields that should not be here" can always be outrun by a new one; "only these may
# appear" cannot.
viol_body <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    und <- setdiff(names(e$body %||% list()), KEYS_BODY)
    if (length(und)) sprintf("%s[%s] has UNDECLARED body key(s): %s", e$section, e$key,
                             paste(und, collapse = ", "))
  }))
}

# Every package stamp inside `inputs` reports a sha_source from the closed vocabulary. Walks the
# nested stamps rather than naming link/fresh/flooded/drift, so a section that starts stamping a
# fifth package is covered without an edit here.
viol_sha_source <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    inp <- e$body[["inputs"]] %||% list()
    unlist(lapply(names(inp), function(k) {
      v <- inp[[k]]
      if (!is.list(v) || is.null(v[["sha_source"]])) return(NULL)
      src <- as.character(v[["sha_source"]])
      if (!src %in% SHA_SOURCES)
        sprintf("%s[%s].inputs.%s.sha_source is free text, not one of {%s}: %s",
                e$section, e$key, k, paste(SHA_SOURCES, collapse = ", "), substr(src, 1, 70))
    }))
  }))
}

viol_keys <- function(prov) {
  want <- list(network = KEYS_NETWORK_INPUTS, floodplain = KEYS_FLOODPLAIN,
               landcover = KEYS_LANDCOVER)
  want_out <- KEYS_OUTPUTS_BY_SECTION
  unlist(lapply(prov_sections(prov), function(e) {
    have <- names(e$body[["inputs"]] %||% list())
    have_out <- names(e$body[["outputs"]] %||% list())
    wo <- want_out[[e$section]]
    out_problem <- if (is.null(wo)) {
      if (length(have_out))
        sprintf("%s[%s] writes an `outputs` block but none is declared for that section",
                e$section, e$key)
    } else {
      c(if (length(setdiff(wo, have_out)))
          sprintf("%s[%s].outputs missing: %s", e$section, e$key,
                  paste(setdiff(wo, have_out), collapse = ", ")),
        if (length(setdiff(have_out, wo)))
          sprintf("%s[%s].outputs has UNDECLARED key(s): %s", e$section, e$key,
                  paste(setdiff(have_out, wo), collapse = ", ")))
    }
    miss <- setdiff(want[[e$section]], have)
    dem_old <- identical(e$section, "floodplain") &&
      identical(e$body[["inputs"]][["dem_resolver"]], DEM_RESOLVER_PRE_CACHE)
    if (dem_old) miss <- setdiff(miss, KEYS_FLOODPLAIN_SINCE_DEM_CACHE)
    dem_problem <- if (identical(e$section, "floodplain") && !dem_old) {
      dc <- e$body[["run"]][["dem_cache"]]
      if (is.null(dc)) sprintf("floodplain[%s] run has no dem_cache block (written by #122's code: resolver %s)",
                               e$key, format(e$body[["inputs"]][["dem_resolver"]]))
      else if (length(setdiff(FP_DEM_CACHE_RECORD, names(dc))))
        sprintf("floodplain[%s] run$dem_cache missing: %s", e$key,
                paste(setdiff(FP_DEM_CACHE_RECORD, names(dc)), collapse = ", "))
      else if (!isTRUE(dc[["status"]] %in% c("hit", "miss")))
        sprintf("floodplain[%s] run$dem_cache$status is neither hit nor miss: %s", e$key,
                format(dc[["status"]]))
    }
    # WHITELIST, not just a completeness check: an UNDECLARED key is reported too. A denylist grep
    # for secret-shaped strings can always be outrun by a new field; "only these keys may appear"
    # cannot.
    undeclared <- setdiff(have, want[[e$section]])
    extra <- if (identical(e$section, "network")) {
      ll <- e$body[["link_log"]]
      # link_log NULL is legitimate (no log table in the source schema) but must say so.
      if (is.null(ll)) {
        if (is.null(e$body[["link_log_note"]]))
          sprintf("network[%s].link_log is null with no link_log_note", e$key)
      } else {
        m <- setdiff(KEYS_LINK_LOG, names(ll))
        if (length(m)) sprintf("network[%s].link_log missing: %s", e$key,
                               paste(m, collapse = ", "))
      }
    }
    c(if (length(miss)) sprintf("%s[%s].inputs missing: %s", e$section, e$key,
                                paste(miss, collapse = ", ")),
      if (length(undeclared)) sprintf("%s[%s].inputs has UNDECLARED key(s): %s", e$section, e$key,
                                      paste(undeclared, collapse = ", ")),
      out_problem, dem_problem, extra)
  }))
}

# The config-name property, and it is the arm with an EXTERNAL reference (#65). A GRAB reads a
# network somebody else built, so the only honest source for the config that produced it is the log
# row -- a GRAB reporting `built_literal` is claiming a locally-assumed methodology for a network
# this machine did not build, which is exactly the defect measured live in data/neexdzii
# ("default" recorded beside a log row saying "bcfishpass").
#
# Asserting `link_config_name == link_log$config_name` is NOT that check: 01 assigns one from the
# other, so it cannot disagree, and whether it fires would depend on statement order rather than on
# truth. It is kept below as a second arm only because it would catch a FUTURE producer that
# decoupled them; it earns nothing on its own.
viol_config_name <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    if (!identical(e$section, "network")) return(NULL)
    inp <- e$body[["inputs"]] %||% list()
    src <- inp[["link_config_name_source"]]
    nm  <- inp[["link_config_name"]]
    is_grab <- isTRUE(grepl("^GRAB", as.character(inp[["network_source"]] %||% "")))
    log_nm <- (e$body[["link_log"]] %||% list())[["config_name"]]
    c(if (is.null(src) || !as.character(src) %in%
            c("built_literal", "link_log", "unresolved"))
        sprintf("network[%s].inputs.link_config_name_source is not one of {built_literal, link_log, unresolved}: %s",
                e$key, substr(as.character(src %||% "<absent>"), 1, 40)),
      if (is_grab && identical(as.character(src), "built_literal"))
        sprintf("network[%s] GRABbed its network but reports link_config_name_source = built_literal -- it is asserting a config this machine did not run",
                e$key),
      if (identical(as.character(src), "link_log") && !is.null(log_nm) && !is.na(log_nm) &&
            !identical(as.character(nm), as.character(log_nm)))
        sprintf("network[%s] link_config_name '%s' disagrees with link_log.config_name '%s'",
                e$key, as.character(nm), as.character(log_nm)),
      if (identical(as.character(src), "unresolved") && !is.null(nm) && !is.na(nm))
        sprintf("network[%s] reports an unresolved config source but names a config anyway: %s",
                e$key, as.character(nm)))
  }))
}

# The schema version, and the reason it is a property at all (#65). Until now it was asserted
# NOWHERE -- it appeared only in the skeleton, in an unconditional overwrite on every read, and in a
# fixture. That overwrite is the sharp edge: `fp_prov_read` stamps the CURRENT version on whatever
# it reads, so bumping the constant and re-running only step 2 labels a file v2 while its network
# and landcover sections are still v1 content, and stac_floodplains_bc is downstream of that label.
#
# This check alone cannot see that -- a version equality is a claim about a number. What makes the
# label honest is this PAIRED with viol_keys, which now requires the v2 field set (`outputs` +
# `outputs_hash`) on every section declared to write one, so a v1 section under a v2 label is
# reported as a missing outputs block. Neither is sufficient alone; say so rather than let the
# version check look like it is doing the work.
viol_schema_version <- function(prov) {
  v <- prov[["schema_version"]]
  c(if (is.null(v)) "provenance.json has no schema_version",
    if (!is.null(v) && !identical(as.integer(v), as.integer(FP_PROV_SCHEMA_VERSION)))
      sprintf("schema_version is %s but this guard checks %s", as.character(v),
              FP_PROV_SCHEMA_VERSION))
}

# Anchored on the query-parameter form so a `sig` COLUMN or a word ending in "se" cannot trip it,
# while an actual token in any href does.
CRED_RE <- "[?&](sig|se|st|sv|sp|skoid|sktid)="
viol_creds <- function(txt) {
  hits <- grep(CRED_RE, txt, value = TRUE)
  if (length(hits)) sprintf("credential-shaped query parameter found (%d line(s)), first: %s",
                            length(hits), substr(hits[1], 1, 80))
}

viol_coverage <- function(prov) {
  unlist(lapply(prov_sections(prov), function(e) {
    if (!identical(e$section, "landcover")) return(NULL)
    inp <- e$body[["inputs"]] %||% list()
    ids <- inp[["item_ids"]]
    c(if (is.null(inp[["item_ids_complete"]]))
        sprintf("landcover[%s] has no item_ids_complete", e$key),
      # FALSE means drift's single-page fetch was truncated, so the raster was built from a
      # partial item set. That is a wrong raster, not a metadata note -- fail on it.
      if (isFALSE(inp[["item_ids_complete"]]))
        sprintf("landcover[%s] item list was TRUNCATED (item_ids_complete = false)", e$key),
      # PER YEAR, like the item_ids arm below. `all(is.na(unlist(x)))` cannot see ONE missing year:
      # all() needs every year absent, and unlist() DROPS a JSON null outright, so a year written as
      # null is not even a counted NA. Reachable -- fp_raster_content_sha256() returns NA whenever
      # the file is absent or 0 bytes, which is exactly "the writer produced nothing and the record
      # says it did". The old §5 fixture set every year to NA, so it could not tell all from any.
      if (is.null(inp[["classified_content_sha256"]]))
        sprintf("landcover[%s] has no classified raster digest at all", e$key),
      unlist(lapply(names(inp[["classified_content_sha256"]] %||% list()), function(y) {
        dy <- inp[["classified_content_sha256"]][[y]]
        if (is.null(dy) || !length(unlist(dy)) || all(is.na(unlist(dy))))
          sprintf("landcover[%s] year %s has no classified raster digest", e$key, y)
      })),
      # The digest year set must match the years actually modelled, or 2 digests for a 3-year run
      # passes every check above by being internally consistent.
      if (!is.null(inp[["years"]]) && !is.null(inp[["classified_content_sha256"]]) &&
          !setequal(as.character(unlist(inp[["years"]])),
                    names(inp[["classified_content_sha256"]])))
        sprintf("landcover[%s] digest years {%s} do not match modelled years {%s}", e$key,
                paste(names(inp[["classified_content_sha256"]]), collapse = ","),
                paste(unlist(inp[["years"]]), collapse = ",")),
      if (!is.null(ids) && length(ids))
        unlist(lapply(names(ids), function(y)
          if (!length(ids[[y]])) sprintf("landcover[%s] year %s resolved 0 item ids", e$key, y))))
  }))
}

# --- Fixtures ------------------------------------------------------------------------------------
fixture_cfg <- function() {
  d <- file.path(tempdir(), paste0("fpprov", as.integer(runif(1, 1e6, 9e6))))
  dir.create(d, recursive = TRUE, showWarnings = FALSE)
  list(area = "fixture", watershed_group = "TEST", dir_out = d)
}

good_prov <- function() {
  nul <- function(keys) stats::setNames(as.list(rep(NA, length(keys))), keys)
  list(
    area = "fixture", wsg = "TEST", schema_version = FP_PROV_SCHEMA_VERSION,
    network = list(co3 = list(
      inputs = utils::modifyList(
        nul(KEYS_NETWORK_INPUTS),
        list(network_source = "GRAB from fresh", link_config_name = "bcfishpass",
             link_config_name_source = "link_log")),
      inputs_hash = "sha256:aa",
      outputs = stats::setNames(as.list(rep(NA, length(KEYS_NETWORK_OUTPUTS))),
                                KEYS_NETWORK_OUTPUTS),
      outputs_hash = "sha256:aa2",
      link_log = utils::modifyList(nul(KEYS_LINK_LOG), list(config_name = "bcfishpass")),
      run = list(datetime_utc = "2026-09-01T00:00:00Z"))),
    floodplain = list(co_ff04 = list(
      inputs = utils::modifyList(nul(KEYS_FLOODPLAIN), list(dem_resolver = DEM_RESOLVER_PRE_CACHE)),
      inputs_hash = "sha256:bb",
      outputs = nul(KEYS_FLOODPLAIN_OUTPUTS), outputs_hash = "sha256:bb2",
      run = list(datetime_utc = "2026-09-01T00:00:00Z", toolchain = TOOLCHAIN_FIXTURE))),
    landcover = list(co_ff04 = list(
      # modifyList, NOT c(): `c()` APPENDS, so a key present in both halves lands twice and `$`
      # then returns the first one -- which is how a later assignment silently fails to take.
      inputs = utils::modifyList(
        nul(KEYS_LANDCOVER),
        list(item_ids = list(`2017` = list("09U-2017"), `2023` = list("09U-2023")),
             item_ids_complete = TRUE,
             # `years` must agree with the digest year set, or the fixture is not a clean one --
             # it was NA here, which made the new year-set assertion fire on the good fixture.
             years = list(2017L, 2023L),
             classified_content_sha256 = list(`2017` = "sha256:11", `2023` = "sha256:22"))),
      inputs_hash = "sha256:cc",
      outputs = stats::setNames(as.list(rep(NA, length(KEYS_LANDCOVER_OUTPUTS))),
                                KEYS_LANDCOVER_OUTPUTS),
      outputs_hash = "sha256:cc2",
      run = list(datetime_utc = "2026-09-01T00:00:00Z", toolchain = TOOLCHAIN_FIXTURE))))
}

# --- The cached DEM against the digest a floodplain entry recorded (#122) -------------------------
# Before #122 the DEM was never written, so `dem_content_sha256` could not be reconciled and 7c said
# so. Step 2 now caches it as data/<area>/<run$dem_cache$path> with a JSON sidecar. The cache is
# shared by every scenario of a species and by attribute_tag.R, and a later run with a different key
# REPLACES it, so a file that no longer digests as recorded is not by itself a defect. Pure, so 5h
# can drive it. In order:
#   - the recorded path must be the one the entry's network layer implies (dem_<sp><order>.tif): a
#     path checked only against itself would read a wrong one as "replaced since" and pass;
#   - no file: the record is unverifiable, not contradicted (skip);
#   - a sidecar under the recorded key whose digest differs from the record is a mismatch, even if
#     the file itself digests as recorded (only a hand-edited sidecar reaches that, and it is wrong);
#   - otherwise the file digesting as recorded is a match, whatever the sidecar's key (a key moves
#     with Last-Modified or a toolchain upgrade while the cells stay put);
#   - a different digest under the recorded key is a mismatch, and under another key a skip.
dem_cache_reconcile <- function(record_sha, dc, dd, network_layer) {
  if (is.null(dc)) return(list(verdict = "skip", why = "written before the DEM cache (#122)"))
  want <- paste0("dem_", sub("^streams_", "", as.character(network_layer)), ".tif")
  if (!identical(as.character(dc[["path"]]), want))
    return(list(verdict = "mismatch", why = paste0("recorded path ", format(dc[["path"]]),
                                                     ", but network_layer implies ", want)))
  f  <- file.path(dd, want)
  if (!file.exists(f)) return(list(verdict = "skip", why = paste0(want, " has been removed")))
  fj <- sub("[.]tif$", ".json", f)
  side <- if (file.exists(fj)) tryCatch(jsonlite::read_json(fj), error = function(e) NULL) else NULL
  same_key <- !is.null(side) && identical(side[["key_sha256"]], dc[["key_sha256"]])
  if (same_key && !identical(side[["dem_content_sha256"]], as.character(record_sha)))
    return(list(verdict = "mismatch", why = paste0(basename(fj), " records ", side[["dem_content_sha256"]],
                                                     " under the entry's own key")))
  got <- fp_raster_content_sha256(f)
  if (identical(got, as.character(record_sha))) return(list(verdict = "match", why = want))
  if (same_key) return(list(verdict = "mismatch", why = paste0(want, " digests ", got,
                                                                 " under the entry's own key")))
  list(verdict = "skip", why = paste0(want, if (is.null(side)) " has no readable sidecar" else
                                       " has been replaced under another key since"))
}

# --- 1. Determinism -------------------------------------------------------------------------------
cat("\n1. Determinism — `inputs` is byte-stable across two writes\n")
{
  cfg <- fixture_cfg()
  g <- good_prov()
  fp_prov_set(cfg, "landcover", "co_ff04", g$landcover$co_ff04)
  a <- readLines(fp_prov_path(cfg), warn = FALSE)
  # Rebuild the same content with the keys supplied in a DIFFERENT order: two runs must agree on
  # bytes because of the content, not because R happened to build the list the same way.
  shuffled <- g$landcover$co_ff04
  shuffled$inputs <- shuffled$inputs[rev(seq_along(shuffled$inputs))]
  fp_prov_set(cfg, "landcover", "co_ff04", shuffled)
  b <- readLines(fp_prov_path(cfg), warn = FALSE)
  check(identical(a, b), "two writes of identical content produce identical bytes")

  # MUST-FAIL: a run-event field inside `inputs` makes the two writes differ.
  drifted <- g$landcover$co_ff04
  drifted$inputs$datetime_utc <- "2026-09-01T00:00:00Z"
  fp_prov_set(cfg, "landcover", "co_ff04", drifted)
  c1 <- readLines(fp_prov_path(cfg), warn = FALSE)
  drifted$inputs$datetime_utc <- "2026-09-01T00:00:01Z"
  fp_prov_set(cfg, "landcover", "co_ff04", drifted)
  c2 <- readLines(fp_prov_path(cfg), warn = FALSE)
  check(!identical(c1, c2), "must-fail: a run-event field in `inputs` DOES break byte stability")
  # ISSUE ACCEPTANCE CRITERION 2, and it has no other test: "changing the config, bumping a
  # package, or the remote landcover being reprocessed each produce a VISIBLY different block".
  # Byte-stability alone is satisfied by a writer that records nothing at all, so the positive
  # direction has to be asserted too.
  base <- fp_prov_hash(g$landcover$co_ff04$inputs)
  perturb <- function(f) { h <- g$landcover$co_ff04$inputs; fp_prov_hash(f(h)) }
  check(perturb(function(h) { h$res <- 20; h }) != base,
        "criterion 2: changing a model parameter MOVES inputs_hash")
  check(perturb(function(h) { h$drift <- list(version = "9.9.9"); h }) != base,
        "criterion 2: bumping a package version MOVES inputs_hash")
  # `[[` and an existence premise, not `$<-`. After the #64 rename this read `h$classified_sha256$...`
  # for a while: `$<-` CREATES a missing key, so the hash still moved and the check still passed --
  # having silently become "adding an arbitrary key moves inputs_hash", which is a different and
  # much weaker claim. Assert the key is there before perturbing it.
  check(!is.null(g$landcover$co_ff04$inputs[["classified_content_sha256"]][["2017"]]),
        "premise: the digest being perturbed below actually exists in the fixture")
  check(perturb(function(h) { h[["classified_content_sha256"]][["2017"]] <- "sha256:ff"; h }) != base,
        "criterion 2: a reprocessed landcover raster MOVES inputs_hash")
  check(perturb(function(h) h) == base, "an unchanged input does NOT move inputs_hash")

  # --- outputs_hash is a SECOND hash, not part of the first (#65) -----------------------------
  # Routed through fp_prov_set and read back off DISK, deliberately. Perturbing fp_prov_hash()
  # directly could not fail: that function is handed `value$inputs` and structurally cannot see
  # `outputs`, so the assertion would be true of a writer that folded outputs in as happily as of
  # one that did not. The mutant this guards is somebody writing `fp_prov_hash(value)` in
  # fp_prov_set, and only the written file can see it.
  cfg2 <- fixture_cfg()
  ent <- g$floodplain$co_ff04
  ent$outputs <- list(floodplain_content_sha256 = "sha256:aaa")
  fp_prov_set(cfg2, "floodplain", "co_ff04", ent)
  w1 <- jsonlite::read_json(fp_prov_path(cfg2), simplifyVector = FALSE)$floodplain$co_ff04
  ent$outputs <- list(floodplain_content_sha256 = "sha256:bbb")
  fp_prov_set(cfg2, "floodplain", "co_ff04", ent)
  w2 <- jsonlite::read_json(fp_prov_path(cfg2), simplifyVector = FALSE)$floodplain$co_ff04
  check(!is.null(w1[["outputs_hash"]]) && !is.null(w2[["outputs_hash"]]),
        "premise: fp_prov_set actually wrote an outputs_hash for both")
  check(identical(w1[["inputs_hash"]], w2[["inputs_hash"]]),
        "a changed OUTPUT does NOT move inputs_hash (the two questions stay separate)")
  check(!identical(w1[["outputs_hash"]], w2[["outputs_hash"]]),
        "a changed OUTPUT DOES move outputs_hash")

  # ... and absence stays absence. An unconditional assignment would stamp every entry with a null
  # outputs_hash -- fp_prov_hash(NULL) is NA_character_ -- and viol_split's "outputs_hash with no
  # outputs" arm could then never fire.
  cfg3 <- fixture_cfg()
  # Built by REMOVAL from the fixture, not by picking a section that happens to have no outputs --
  # every section gains one as the phases land, and a mutant built the other way silently stops
  # being a mutant.
  no_out <- g$floodplain$co_ff04; no_out$outputs <- NULL; no_out$outputs_hash <- NULL
  check(is.null(no_out[["outputs"]]), "premise: the mutant really has no outputs block")
  fp_prov_set(cfg3, "floodplain", "co_ff04", no_out)
  w3 <- jsonlite::read_json(fp_prov_path(cfg3), simplifyVector = FALSE)$floodplain$co_ff04
  check(!"outputs_hash" %in% names(w3),
        "an entry with no `outputs` gets NO outputs_hash key at all, not a null one")

  # An outputs-only write would blank `inputs` -- fp_prov_set REPLACES the whole entry -- and set
  # inputs_hash to NA. That is the shape #72's vector digest will arrive in, so refuse it now.
  check(tryCatch({ fp_prov_set(cfg3, "floodplain", "x", list(outputs = list(a = 1),
                                                             run = list(datetime_utc = "z")))
                   FALSE }, error = function(e) grepl("no `inputs` block", conditionMessage(e))),
        "must-fail: an outputs-only write IS refused (it would blank the inputs half)")
  # ... and the shape that DEFEATED that guard while it read with `$`. Partial matching resolves
  # `value$inputs` to `inputs_hash`, so an entry carrying the hash and no inputs block sailed
  # through the refusal written for exactly it. The premise is asserted so nobody tidies `[[` back.
  hash_only <- list(inputs_hash = "sha256:x", outputs = list(a = 1),
                    run = list(datetime_utc = "z"))
  check(is.null(hash_only[["inputs"]]) && !is.null(hash_only$inputs),
        "premise: `$` DOES partial-match inputs -> inputs_hash (why fp_prov_set uses `[[`)")
  check(tryCatch({ fp_prov_set(cfg3, "floodplain", "y", hash_only); FALSE },
                 error = function(e) grepl("no `inputs` block", conditionMessage(e))),
        "restored defect: an entry with ONLY an inputs_hash IS refused, not partial-matched")
}

# --- 2. inputs/run split ---------------------------------------------------------------------------
cat("\n2. Split — `inputs` carries no run-event field\n")
{
  g <- good_prov()
  check(length(viol_split(g)) == 0, "clean fixture reports no split violation")
  b <- g
  b$floodplain$co_ff04$inputs$datetime_utc <- "2026-09-01T00:00:00Z"
  v <- viol_split(b)
  # Do not assert the COUNT: `datetime_utc` is also in `run`, so this one edit legitimately trips
  # both arms of the check. Asserting one violation would fail on correct behaviour.
  check(any(grepl("datetime_utc", v)),
        "must-fail: a run-event field in `inputs` IS reported")
  b2 <- g
  b2$network$co3$inputs$run_id <- "x"; b2$network$co3$run$run_id <- "x"
  check(length(viol_split(b2)) >= 1, "must-fail: an overlapping inputs/run key IS reported")
  # The absolute assertions: set arithmetic on an ABSENT run block is silent, so test it directly.
  b3 <- g; b3$floodplain$co_ff04$run <- NULL
  check(any(grepl("no `run` block", viol_split(b3))),
        "must-fail: a section that LOST its whole run block IS reported")
  b4 <- g; b4$network$co3$run <- list(host = "host1")
  check(any(grepl("no datetime_utc", viol_split(b4))),
        "must-fail: a run block without datetime_utc IS reported")
  b5 <- g; b5$landcover$co_ff04$inputs_hash <- NULL
  check(any(grepl("no inputs_hash", viol_split(b5))), "must-fail: a missing inputs_hash IS reported")

  # The toolchain block. It is the one field #64 adds and the only one §6's producer/guard drift
  # check cannot see, so its three failure shapes are exercised here or it is not a guard at all.
  b6 <- g; b6$landcover$co_ff04$run$toolchain <- NULL
  check(any(grepl("no toolchain block", viol_split(b6))),
        "must-fail: a landcover run with NO toolchain IS reported")
  b7 <- g; b7$floodplain$co_ff04$run$toolchain$gdal <- NULL
  check(any(grepl("toolchain missing: gdal", viol_split(b7))),
        "must-fail: a toolchain missing one member IS reported")
  # All five present and all NA -- otherwise the "missing member" arm fires first and this stops
  # testing the arm it names. Derive it from KEYS_TOOLCHAIN so adding a member cannot rot it.
  b8 <- g
  b8$landcover$co_ff04$run$toolchain <- stats::setNames(
    as.list(rep(NA_character_, length(KEYS_TOOLCHAIN))), KEYS_TOOLCHAIN)
  check(any(grepl("entirely NA", viol_split(b8))),
        "must-fail: an all-NA toolchain IS reported (an absence wearing a key)")
  # terra's GDAL/PROJ (#117) are required by step time. The clean fixture is dated before the
  # cutover and carries neither, so it is the "old record" arm; moving its date past the cutover is
  # the must-fail, and a repair whose previous_datetime_utc is old must keep it old.
  check(!any(grepl("terra's", viol_split(g))),
        "a record whose step predates #117's cutover is not required to carry gdal_terra/proj_terra")
  b9 <- g; b9$floodplain$co_ff04$run$datetime_utc <- "2026-10-14T00:00:00Z"
  check(any(grepl("missing terra's gdal_terra, proj_terra", viol_split(b9))),
        "must-fail: a record written after #117's cutover without terra's GDAL/PROJ IS reported")
  b10 <- b9; b10$floodplain$co_ff04$run$toolchain[KEYS_TOOLCHAIN_TERRA] <- list("3.13.0", "9.8.1")
  check(!any(grepl("terra's", viol_split(b10))),
        "a post-cutover record carrying gdal_terra/proj_terra passes")
  b11 <- b9; b11$floodplain$co_ff04$run$repairs <- list(list(
    kind = "container_strip", previous_datetime_utc = "2026-09-01T00:00:00Z"))
  check(!any(grepl("terra's", viol_split(b11))),
        "an in-place repair after the cutover does not make a pre-cutover step look new (#126)")
  b12 <- b9; b12$floodplain$co_ff04$run$repairs <- list()
  check(any(grepl("missing terra's", viol_split(b12))),
        "must-fail: an EMPTY repairs list falls back to datetime_utc rather than erroring")
  b13 <- b10; b13$floodplain$co_ff04$run$toolchain$proj_terra <- NA_character_
  check(any(grepl("terra's GDAL/PROJ as NA", viol_split(b13))),
        "must-fail: a post-cutover record with terra's PROJ recorded as NA IS reported")
  # ... and the network section, which writes no raster, must NOT be required to carry one. Setting
  # its toolchain to NULL is a NO-OP -- the fixture never had one, so that mutant is identical() to
  # the clean fixture and the check restates the clean-fixture assertion instead of exercising the
  # exemption. Exercise the exemption by moving the SCOPE, which is the thing that grants it.
  check(!any(grepl("toolchain", viol_split(g))),
        "the network section is not required to carry a toolchain (it writes no raster)")
  local({
    keep <- SECTIONS_WITH_RASTERS
    SECTIONS_WITH_RASTERS <<- c(keep, "network")
    fired <- any(grepl("network\\[co3\\] run has no toolchain", viol_split(g)))
    SECTIONS_WITH_RASTERS <<- keep
    check(fired, "must-fail: had network been in scope, its missing toolchain WOULD be reported")
  })

  # --- The `outputs` sibling (#65) -----------------------------------------------------------
  # Built LOCALLY rather than added to good_prov(): the declared outputs key sets arrive with their
  # producers in later phases, and a fixture carrying a block nothing declares yet would make §3
  # fail for a reason that is not a defect.
  o3 <- g   # the clean fixture already carries a well-formed outputs/outputs_hash pair
  check(!is.null(o3$floodplain$co_ff04[["outputs"]]) &&
          !is.null(o3$floodplain$co_ff04[["outputs_hash"]]),
        "premise: the fixture carries a well-formed outputs/outputs_hash pair")
  check(length(viol_split(o3)) == 0, "a well-formed outputs/outputs_hash pair passes")
  o <- g; o$floodplain$co_ff04$outputs_hash <- NULL
  check(any(grepl("no outputs_hash", viol_split(o))),
        "must-fail: an `outputs` block with no outputs_hash IS reported")
  o2 <- g; o2$floodplain$co_ff04$outputs <- NULL
  check(any(grepl("outputs_hash with no `outputs`", viol_split(o2))),
        "must-fail: an outputs_hash with no `outputs` block IS reported (the inverse)")
  o4 <- o3; o4$floodplain$co_ff04$outputs$datetime_utc <- "2026-09-01T00:00:00Z"
  check(any(grepl("outputs carries run-event field", viol_split(o4))),
        "must-fail: a run-event field in `outputs` IS reported")
  o5 <- o3; o5$floodplain$co_ff04$outputs$flood_factor <- 4
  check(any(grepl("inputs/outputs key sets overlap", viol_split(o5))),
        "must-fail: a key in BOTH inputs and outputs IS reported")
  o6 <- o3; o6$floodplain$co_ff04$outputs$toolchain <- list()
  check(any(grepl("outputs/run key sets overlap", viol_split(o6))),
        "must-fail: a key in BOTH outputs and run IS reported")

  # The body-level whitelist. `inputs` has had an undeclared-key rule since #33; its SIBLINGS never
  # did, which is the gap that let `link_log` carry two RUN_FIELDS unnoticed.
  check(length(viol_body(g)) == 0, "clean fixture declares every BODY key")
  bb <- g; bb$landcover$co_ff04$notes <- "a field nobody declared"
  check(any(grepl("UNDECLARED body key", viol_body(bb))),
        "must-fail: an undeclared SIBLING of `inputs` IS reported")
  check(length(viol_body(o3)) == 0, "outputs/outputs_hash are declared body keys")

  # sha_source is a closed vocabulary, and the check has an EXTERNAL reference: the live
  # fp_pkg_stamp() must itself report a value the constant admits, so the producer and the
  # vocabulary cannot drift apart silently.
  check(fp_pkg_stamp("terra")$sha_source %in% SHA_SOURCES,
        sprintf("fp_pkg_stamp() reports a declared sha_source (got: %s)",
                fp_pkg_stamp("terra")$sha_source))
  sg <- g; sg$floodplain$co_ff04$inputs$flooded <- list(version = "0.5.0", sha = NA,
                                                        sha_source = "unresolved_version_mismatch")
  check(length(viol_sha_source(sg)) == 0, "a closed-vocabulary sha_source passes")
  sb <- g
  # The EXACT string measured in data/neexdzii before the fix -- a $HOME path and a sibling
  # checkout version, inside the half that is hashed.
  sb$floodplain$co_ff04$inputs$flooded <- list(version = "0.5.0", sha = NA, sha_source =
    "unresolved (checkout at /Users/someone/Projects/repo/flooded is 0.6.0, installed is 0.5.0)")
  check(any(grepl("free text", viol_sha_source(sb))),
        "restored defect: the OLD free-text sha_source IS reported (why the vocabulary closed)")
}

# --- 3. Declared keys -------------------------------------------------------------------------------
cat("\n3. Declared keys — present, null where absent\n")
{
  g <- good_prov()
  check(length(viol_keys(g)) == 0, "clean fixture declares every key")
  b <- g; b$landcover$co_ff04$inputs$item_hash <- NULL
  check(any(grepl("item_hash", viol_keys(b))), "must-fail: one dropped key IS reported")
  # The uniform case: EVERY section loses the same field. A cross-section consistency check has no
  # variance to see here and would pass; an absolute assertion does not.
  u <- g
  u$network$co3$link_log$run_uid <- NULL
  check(any(grepl("run_uid", viol_keys(u))),
        "must-fail: a UNIFORMLY dropped key IS reported (no variance to detect)")
  n <- g; n$network$co3$link_log <- NULL
  check(any(grepl("link_log_note", viol_keys(n))),
        "must-fail: a null link_log with no note IS reported")
  x <- g; x$floodplain$co_ff04$inputs$surprise <- 1
  check(any(grepl("UNDECLARED", viol_keys(x))),
        "must-fail: an UNDECLARED key IS reported (whitelist, not just completeness)")
  n2 <- n; n2$network$co3$link_log_note <- "no log table in source schema"
  check(length(viol_keys(n2)) == 0, "a null link_log WITH a note passes")
  # The DEM cache keys (#122), required of any entry not written by pre-#122 code, which is told by
  # its resolver string. The clean fixture carries that string, so dropping dem_source from it is the
  # "old record" arm.
  d0 <- g; d0$floodplain$co_ff04$inputs$dem_source <- NULL
  check(length(viol_keys(d0)) == 0,
        "a pre-#122 floodplain entry need not carry dem_source or run$dem_cache")
  d0b <- d0; d0b$floodplain$co_ff04$run$datetime_utc <- "2027-01-01T00:00:00Z"
  check(length(viol_keys(d0b)) == 0,
        "pre-#122 code running AFTER the merge date is still a pre-#122 entry (no clock in the rule)")
  d1 <- d0; d1$floodplain$co_ff04$inputs$dem_resolver <- "flooded::fl_dem_aoi(source = dem_source)"
  check(any(grepl("inputs missing: dem_source", viol_keys(d1))),
        "must-fail: a #122 entry without dem_source IS reported")
  check(any(grepl("no dem_cache block", viol_keys(d1))),
        "must-fail: a #122 entry without run$dem_cache IS reported")
  d1b <- d0; d1b$floodplain$co_ff04$inputs$dem_resolver <- NA
  check(any(grepl("inputs missing: dem_source", viol_keys(d1b))),
        "must-fail: an entry with no resolver at all is held to #122's keys, not excused")
  d2 <- g; d2$floodplain$co_ff04$inputs$dem_resolver <- "flooded::fl_dem_aoi(source = dem_source)"
  d2$floodplain$co_ff04$run$dem_cache <- list(status = "hit", key_sha256 = "sha256:k", path = "dem_co3.tif",
                                              last_modified = "x", etag = "y")
  check(length(viol_keys(d2)) == 0, "a #122 entry carrying both passes")
  d3 <- d2; d3$floodplain$co_ff04$run$dem_cache$etag <- NULL
  check(any(grepl("dem_cache missing: etag", viol_keys(d3))),
        "must-fail: a dem_cache block missing a member IS reported")
  d4 <- d2; d4$floodplain$co_ff04$run$dem_cache$status <- "cached"
  check(any(grepl("neither hit nor miss", viol_keys(d4))),
        "must-fail: a dem_cache status outside {hit, miss} IS reported")
  # Pins the `$` partial-matching trap: read with `$`, `link_log` resolves to `link_log_note` and
  # this case reports a spurious 9-field violation. Read with `[[`, it does not.
  check(is.null(n2$network$co3[["link_log"]]) && !is.null(n2$network$co3$link_log),
        "premise: `$` DOES partial-match link_log -> link_log_note (why this file uses `[[`)")

  # The `outputs` whitelist works in both directions, like the `inputs` one (#65).
  om <- g; om$network$co3$outputs$n_segments <- NULL
  check(any(grepl("outputs missing: n_segments", viol_keys(om))),
        "must-fail: a dropped OUTPUTS key IS reported")
  ou <- g; ou$network$co3$outputs$surprise <- 1
  check(any(grepl("outputs has UNDECLARED", viol_keys(ou))),
        "must-fail: an undeclared OUTPUTS key IS reported")
  # A section that writes outputs while declaring none. Exercised by moving the SCOPE -- the thing
  # that grants the exemption -- rather than by naming a section that happens to have no outputs,
  # which would stop being a mutant the moment that section gained one.
  local({
    keep <- KEYS_OUTPUTS_BY_SECTION
    KEYS_OUTPUTS_BY_SECTION <<- keep["network"]
    fired <- any(grepl("none is declared for that section", viol_keys(g)))
    KEYS_OUTPUTS_BY_SECTION <<- keep
    check(fired, "must-fail: an outputs block in a section that declares none IS reported")
  })
  check(length(viol_keys(g)) == 0, "... and the scope is restored (the clean fixture still passes)")
}

# --- 3c. The composition sibling (#108) -----------------------------------------------------------
cat("\n3c. Composition sibling — declared, landcover-only, and never stale\n")
{
  g <- good_prov()
  g$landcover$co_ff04$inputs$change_interval <- list(2017L, 2023L)
  cp <- list(
    inputs = utils::modifyList(
      stats::setNames(as.list(rep(NA, length(KEYS_COMPOSITION_INPUTS))), KEYS_COMPOSITION_INPUTS),
      list(classified_content_sha256 = list(`2017` = "sha256:11", `2023` = "sha256:22"),
           floodplain_outputs_hash = "sha256:bb2", change_interval = list(2017L, 2023L))),
    inputs_hash = "sha256:dd",
    outputs = stats::setNames(as.list(rep(NA, length(KEYS_COMPOSITION_OUTPUTS))), KEYS_COMPOSITION_OUTPUTS),
    outputs_hash = "sha256:dd2",
    run = list(datetime_utc = "2026-10-02T00:00:00Z", toolchain = TOOLCHAIN_FIXTURE))
  g$landcover$co_ff04$composition <- cp
  check(length(c(viol_composition(g), viol_body(g), viol_keys(g), viol_split(g))) == 0,
        "a landcover entry with a well-formed composition sibling passes every property")
  check(length(viol_composition(good_prov())) == 0, "an entry with NO composition passes (forward-only)")
  st <- g; st$landcover$co_ff04$composition$inputs$classified_content_sha256$`2023` <- "sha256:old"
  check(any(grepl("STALE: its classified", viol_composition(st))),
        "must-fail: a composition computed from other classified rasters IS reported stale")
  st2 <- g; st2$landcover$co_ff04$composition$inputs$transition_content_sha256 <- "sha256:old"
  check(any(grepl("STALE: its transition", viol_composition(st2))),
        "must-fail: a composition computed from another transition IS reported stale")
  wh <- g; wh$floodplain$co_ff04$composition <- cp
  check(any(grepl("only landcover may", viol_composition(wh))),
        "must-fail: a composition block outside landcover IS reported")
  ud <- g; ud$landcover$co_ff04$composition$inputs$surprise <- 1
  check(any(grepl("UNDECLARED", viol_composition(ud))),
        "must-fail: an undeclared composition input IS reported")
  ci <- g; ci$landcover$co_ff04$composition$inputs$change_interval <- list(2018L, 2023L)
  check(any(grepl("STALE: its change_interval", viol_composition(ci))),
        "must-fail: a composition over another change_interval IS reported stale")
  sf2 <- g; sf2$floodplain$co_ff04$outputs_hash <- "sha256:new"
  check(any(grepl("STALE: its floodplain", viol_composition(sf2))),
        "must-fail: a composition whose floodplain record has since moved IS reported stale")
  nh <- g; nh$landcover$co_ff04$composition$outputs_hash <- NULL
  check(any(grepl("outputs_hash", viol_composition(nh))),
        "must-fail: a composition with no outputs_hash IS reported")
  ob <- g; ob$landcover$co_ff04$surprise_sibling <- list()
  check(any(grepl("UNDECLARED body", viol_body(ob))),
        "must-fail: an undeclared SIBLING is still reported by the body whitelist")
}

# --- 3d. The habitat sibling (#104) ---------------------------------------------------------------
cat("\n3d. Habitat sibling — declared, network-only, whole-network entries only\n")
{
  g <- good_prov()
  g$network$all2 <- g$network$co3
  g$network$all2$inputs$species <- FP_SPECIES_WHOLE
  hb <- list(
    inputs = utils::modifyList(
      stats::setNames(as.list(rep(NA, length(KEYS_HABITAT_INPUTS))), KEYS_HABITAT_INPUTS),
      list(read_schema = g$network$all2$inputs$read_schema,
           watershed_group = g$network$all2$inputs$watershed_group,
           fwapg_sha_source = "unresolved")),
    inputs_hash = "sha256:hh",
    outputs = stats::setNames(as.list(rep(NA, length(KEYS_HABITAT_OUTPUTS))), KEYS_HABITAT_OUTPUTS),
    outputs_hash = "sha256:hh2",
    run = list(datetime_utc = "2026-10-11T00:00:00Z"))
  g$network$all2$habitat <- hb
  check(length(c(viol_habitat(g), viol_body(g), viol_keys(g), viol_split(g))) == 0,
        "a whole-network entry with a well-formed habitat sibling passes every property")
  check(length(viol_habitat(good_prov())) == 0, "an entry with NO habitat passes (species mode)")
  sp <- g; sp$network$co3$habitat <- hb
  check(any(grepl("not a whole-network entry", viol_habitat(sp))),
        "must-fail: a habitat block on a species entry IS reported")
  wh <- g; wh$floodplain$co_ff04$habitat <- hb
  check(any(grepl("only network may", viol_habitat(wh))),
        "must-fail: a habitat block outside network IS reported")
  ud <- g; ud$network$all2$habitat$inputs$surprise <- 1
  check(any(grepl("UNDECLARED", viol_habitat(ud))),
        "must-fail: an undeclared habitat input IS reported")
  ms <- g; ms$network$all2$habitat$inputs$read_schema <- "elsewhere"
  check(any(grepl("another schema or group", viol_habitat(ms))),
        "must-fail: a habitat table read from another schema than its network IS reported")
  fs <- g; fs$network$all2$habitat$inputs$fwapg_sha_source <- "unresolved (no log row)"
  check(any(grepl("fwapg_sha_source", viol_habitat(fs))),
        "must-fail: a free-text fwapg_sha_source IS reported")
  nh <- g; nh$network$all2$habitat$outputs_hash <- NULL
  check(any(grepl("outputs_hash", viol_habitat(nh))),
        "must-fail: a habitat block with no outputs_hash IS reported")
  nb <- g; nb$network$all2$habitat <- NULL
  check(any(grepl("no habitat record", viol_habitat(nb))),
        "must-fail: a whole-network entry with NO habitat record IS reported")
}

# --- 3b. The config that produced the network -----------------------------------------------------
cat("\n3b. link_config_name — a GRAB may not assert a locally-assumed config\n")
{
  g <- good_prov()
  check(length(viol_config_name(g)) == 0, "clean fixture reports no config-name violation")
  # THE RESTORED DEFECT, in the exact shape measured live in data/neexdzii: a GRAB from `fresh`
  # recording link_config_name = "default" from this script's own literal, beside a log row saying
  # "bcfishpass". Every other property in this file passed on that file.
  b <- g
  b$network$co3$inputs$link_config_name <- "default"
  b$network$co3$inputs$link_config_name_source <- "built_literal"
  check(any(grepl("did not run", viol_config_name(b))),
        "restored defect: a GRAB claiming a built_literal config IS reported")
  # ... and a BUILD claiming it is fine, which is what stops the guard being "refuse everything".
  ok_build <- g
  ok_build$network$co3$inputs$network_source <- "BUILD into neexdzii"
  ok_build$network$co3$inputs$link_config_name <- LNK_BUILD_CONFIG_EXPECTED
  ok_build$network$co3$inputs$link_config_name_source <- "built_literal"
  check(length(viol_config_name(ok_build)) == 0,
        "a BUILD reporting its own literal is NOT a false refusal")
  b2 <- g; b2$network$co3$inputs$link_config_name_source <- "guessed"
  check(any(grepl("not one of", viol_config_name(b2))),
        "must-fail: an out-of-vocabulary config source IS reported")
  b3 <- g; b3$network$co3$inputs$link_config_name <- "something_else"
  check(any(grepl("disagrees with link_log", viol_config_name(b3))),
        "must-fail: a link_log-sourced name that disagrees with the log row IS reported")
  b4 <- g
  b4$network$co3$inputs$link_config_name_source <- "unresolved"
  check(any(grepl("names a config anyway", viol_config_name(b4))),
        "must-fail: an unresolved source that still names a config IS reported")
  b5 <- b4; b5$network$co3$inputs$link_config_name <- NA
  check(length(viol_config_name(b5)) == 0, "unresolved WITH a null name passes")

  # The schema version, and the PAIR that makes the label mean something.
  check(length(viol_schema_version(g)) == 0, "clean fixture carries the current schema_version")
  v1 <- g; v1$schema_version <- 1L
  check(any(grepl("schema_version is 1", viol_schema_version(v1))),
        "must-fail: a stale schema_version IS reported")
  v0 <- g; v0$schema_version <- NULL
  check(any(grepl("no schema_version", viol_schema_version(v0))),
        "must-fail: a missing schema_version IS reported")
  # The shape fp_prov_read actually produces: the version is REWRITTEN on every read, so a file
  # whose sections predate the bump still claims the new version. The version check cannot see that
  # -- viol_keys is what does, by requiring the v2 field set.
  vp <- g; vp$landcover$co_ff04$outputs <- NULL; vp$landcover$co_ff04$outputs_hash <- NULL
  check(length(viol_schema_version(vp)) == 0,
        "premise: a v1-content section under a v2 label passes the VERSION check (it cannot see it)")
  check(any(grepl("landcover\\[co_ff04\\].outputs missing", viol_keys(vp))),
        "... and viol_keys IS what reports it -- the two together, never the version alone")
}

# --- 4. No credentials --------------------------------------------------------------------------------
cat("\n4. Credentials — no SAS token reaches the file\n")
{
  cfg <- fixture_cfg()
  fp_prov_set(cfg, "landcover", "co_ff04", good_prov()$landcover$co_ff04)
  clean <- readLines(fp_prov_path(cfg), warn = FALSE)
  check(is.null(viol_creds(clean)), "clean fixture carries no credential-shaped parameter")
  # MUST-FAIL: prove the pattern can match before an empty result is read as clean. A search that
  # has never found anything has proven nothing.
  poisoned <- c(clean,
    '  "href": "https://x.blob.core.windows.net/y/z.tif?st=2026-09-01&se=2026-09-02&sig=AbC%3D"')
  check(!is.null(viol_creds(poisoned)),
        "must-fail: an actual SAS token IS matched")
  check(is.null(viol_creds('  "sig_column": "value", "sense": "x", "st": 1')),
        "a `sig`/`se`-prefixed WORD is not a false positive")
}

# --- 5. Coverage ---------------------------------------------------------------------------------------
cat("\n5. Coverage — completeness flag and non-empty year groups\n")
{
  g <- good_prov()
  check(length(viol_coverage(g)) == 0, "clean fixture reports full coverage")
  b <- g; b$landcover$co_ff04$inputs$item_ids_complete <- NULL
  check(any(grepl("item_ids_complete", viol_coverage(b))),
        "must-fail: a missing completeness flag IS reported")
  e <- g; e$landcover$co_ff04$inputs$item_ids[["2020"]] <- list()
  check(any(grepl("year 2020 resolved 0", viol_coverage(e))),
        "must-fail: an EMPTY year group IS reported (the `datetime` vs `start_datetime` trap)")
  tr <- g; tr$landcover$co_ff04$inputs$item_ids_complete <- FALSE
  check(any(grepl("TRUNCATED", viol_coverage(tr))),
        "must-fail: item_ids_complete = FALSE is a FAILURE, not a note")
  nh <- g; nh$landcover$co_ff04$inputs$classified_content_sha256 <- list(`2017` = NA, `2023` = NA)
  check(any(grepl("classified raster digest", viol_coverage(nh))),
        "must-fail: a landcover section with NO content digest IS reported")
  # ONE year, not all. The arm used to be all(is.na(unlist(x))), which needs EVERY year absent --
  # and unlist() drops a JSON null outright, so on a real file (fp_prov_write serializes NA as null)
  # even any() would have missed it. The fixture above sets every year NA, so it could not tell the
  # two apart; these two can.
  n1 <- g
  n1$landcover$co_ff04$inputs$classified_content_sha256 <- list(`2017` = "sha256:11", `2023` = NA)
  check(any(grepl("year 2023 has no classified raster digest", viol_coverage(n1))),
        "must-fail: ONE year missing its digest IS reported (not just all years)")
  # A NULL VALUE keeps its name -- list(a = 1, b = NULL) has length 2 -- so that shape is caught by
  # the per-year arm, not the year-set arm. It is the shape a JSON null parses back to, and the one
  # unlist() would have silently dropped.
  n2 <- g
  n2$landcover$co_ff04$inputs$classified_content_sha256 <- list(`2017` = "sha256:11", `2023` = NULL)
  check(any(grepl("year 2023 has no classified raster digest", viol_coverage(n2))),
        "must-fail: a NULL-valued year IS reported (unlist() would have dropped it)")
  # A year genuinely ABSENT from the map is what the year-set arm is for.
  n2b <- g
  n2b$landcover$co_ff04$inputs$classified_content_sha256 <- list(`2017` = "sha256:11")
  check(any(grepl("do not match modelled years", viol_coverage(n2b))),
        "must-fail: a year DROPPED from the digest map IS reported")
  n3 <- g; n3$landcover$co_ff04$inputs$years <- list(2017L, 2020L, 2023L)
  check(any(grepl("do not match modelled years", viol_coverage(n3))),
        "must-fail: 2 digests for a 3-year run IS reported")
}

# --- 5b. Database-shaped values -------------------------------------------------------------------
# NONE of the checks above could reach the bug that actually shipped. Every fixture here is
# hand-built, so no DBI value ever entered them, and `pq__text` -- the class RPostgres gives a
# `text[]` column -- was serialized by nothing until step 1 met a real log row. It failed with
# "No method asJSON S3 class: pq__text" AFTER the network had been built.
#
# So construct the database shapes offline. This is the fixture axis the rest of the file does not
# vary, and it is the one that matters: the guard runs without a database precisely because most
# runs of it will not have one.
cat("\n5b. Database-shaped values\n")
{
  # A pq__text column is NOT a list: is.list() is FALSE and length() is 1, which is why every
  # earlier type branch skipped it. The value inside is the RAW Postgres array literal.
  pq <- structure(list("{BT,CH,CO}"), class = "pq__text")
  check(!is.list(unclass(pq)[[1]]) && !is.list(pq[[1]]),
        "premise: the inner value is the raw array literal, not a vector")
  got <- fp_prov_scalar(pq)
  check(identical(as.character(got), c("BT", "CH", "CO")),
        "a pq__text column parses to a character vector, not one brace-wrapped string")
  check(is.na(fp_prov_scalar(structure(list("{}"), class = "pq__text"))),
        "an EMPTY pg array is recorded as absent, not as the literal \"{}\"")

  check(identical(as.character(fp_pg_array('{A,"with,comma",C}')), c("A", "with,comma", "C")),
        "a quoted element containing a comma survives the split")
  check(identical(as.character(fp_pg_array("{KISP}")), "KISP") &&
          inherits(fp_pg_array("{KISP}"), "AsIs"),
        "a one-element array keeps ARRAY shape (auto_unbox would collapse it to a scalar)")

  # timestamptz -> the session timezone must not reach the bytes.
  # Restore TZ EXPLICITLY. on.exit() here registers against the global environment, which never
  # exits, so the handler was never called and every later section ran under TZ=UTC -- silently, and
  # in a file whose whole subject is values that must not depend on the session. Same trap the §5c
  # fixture cleanup hit.
  tz <- Sys.getenv("TZ", unset = NA)
  ts <- as.POSIXct("2026-09-02 00:18:57", tz = "UTC")
  Sys.setenv(TZ = "America/Vancouver"); a <- fp_prov_scalar(ts)
  Sys.setenv(TZ = "UTC");               b <- fp_prov_scalar(ts)
  if (is.na(tz)) Sys.unsetenv("TZ") else Sys.setenv(TZ = tz)
  check(identical(a, b) && grepl("Z$", a), "a timestamp serializes in UTC regardless of session TZ")
  check(identical(Sys.getenv("TZ", unset = NA), tz), "the session TZ is restored (on.exit would not have)")

  # And the backstop: anything still unserializable is named by PATH, not by jsonlite's
  # class-only message.
  err <- tryCatch({ fp_prov_assert_serializable(list(inputs = list(nested = new.env())),
                                                "provenance"); "" },
                  error = function(e) conditionMessage(e))
  check(grepl("provenance\\$inputs\\$nested", err),
        "must-fail: an unserializable value IS reported, naming its path")
  check(tryCatch({ fp_prov_assert_serializable(
           list(inputs = list(a = 1, b = I(c("x", "y")), c = NA)), "provenance"); TRUE },
         error = function(e) FALSE),
        "a clean object is not a false alarm")
}

# --- 5c. The content digest is a CONTENT digest -------------------------------------------------
# The property #64 exists to establish: two writes of the SAME VALUES whose containers differ must
# produce the SAME digest. This is the guard that was missing -- the old field hashed the file, so
# it moved with whatever the writer's version put in the header, and nothing here could see it. It
# took two machines to notice; this fixture reaches it offline.
#
# The premise is asserted INLINE, not assumed. If a future terra stops writing the extra metadata
# the two files become byte-identical, the property passes for nothing, and the test quietly stops
# testing. Then the premise line fails instead, naming the real cause.
if (requireNamespace("terra", quietly = TRUE) && requireNamespace("digest", quietly = TRUE)) {
  cat("\n5c. Content digest is invariant to the container\n")
  d <- file.path(tempdir(), paste0("fp_prov_digest_", Sys.getpid()))
  dir.create(d, showWarnings = FALSE, recursive = TRUE)
  # NOT on.exit(): this is the top level of a script, so the "current frame" is the global
  # environment, which never exits -- the handler is registered and simply never called. Verified
  # while writing this: a marker directory survived the run. Clean up explicitly at the end of the
  # block instead. (CLAUDE.md, "`on.exit()` at a script's top level never fires".)
  a <- file.path(d, "a.tif"); b <- file.path(d, "b.tif")

  set.seed(1)
  r <- terra::rast(nrows = 40, ncols = 50, xmin = 0, xmax = 500, ymin = 0, ymax = 400,
                   crs = "EPSG:3005")
  # NAs on purpose: the nodata cells are where the two toolchains disagreed (NaN vs NA_integer_),
  # so a fixture with no missing values cannot reach the failure mode at all.
  terra::values(r) <- sample(c(1:5, NA), terra::ncell(r), replace = TRUE)
  terra::writeRaster(r, a, overwrite = TRUE, datatype = "INT1U")

  # Stand in for the other toolchain: identical values, extra container metadata -- the same
  # gdalcubes NetCDF attributes terra 1.9.11 carries into the header and 1.9.34 drops.
  r2 <- terra::rast(a)
  terra::metags(r2) <- c(crs.GeoTransform = "0 10 0 400 0 -10", data.scale_factor = "1",
                         data.add_offset = "0", data.grid_mapping = "crs")
  terra::writeRaster(r2, b, overwrite = TRUE, datatype = "INT1U")

  fa <- digest::digest(file = a, algo = "sha256")
  fb <- digest::digest(file = b, algo = "sha256")
  check(fa != fb, "premise: the two containers really do differ in bytes")
  check(identical(terra::values(terra::rast(a)), terra::values(terra::rast(b))),
        "premise: the two rasters carry identical cell values")
  check(identical(fp_raster_content_sha256(a), fp_raster_content_sha256(b)),
        "content digest AGREES across differing containers (the #64 property)")

  # ... and it must still be able to fail. A digest that never moves is worse than one that moves
  # too often, so both directions are exercised: a changed value, and a cell becoming nodata.
  rv <- terra::rast(a); v <- terra::values(rv)
  i <- which(!is.na(v))[1]; v[i] <- v[i] + 1; terra::values(rv) <- v
  cc <- file.path(d, "c.tif"); terra::writeRaster(rv, cc, overwrite = TRUE, datatype = "INT1U")
  check(!identical(fp_raster_content_sha256(a), fp_raster_content_sha256(cc)),
        "must-fail: ONE changed cell value MOVES the content digest")

  rn <- terra::rast(a); vn <- terra::values(rn)
  j <- which(!is.na(vn))[2]; vn[j] <- NA; terra::values(rn) <- vn
  dd <- file.path(d, "d.tif"); terra::writeRaster(rn, dd, overwrite = TRUE, datatype = "INT1U")
  check(!identical(fp_raster_content_sha256(a), fp_raster_content_sha256(dd)),
        "must-fail: ONE cell becoming nodata MOVES the content digest")

  # The old implementation, restored. It must FAIL the property above -- otherwise this whole
  # section is decoration and would have passed before the fix as happily as after it.
  old_file_sha <- function(path) paste0("sha256:", digest::digest(file = path, algo = "sha256"))
  check(!identical(old_file_sha(a), old_file_sha(b)),
        "restored defect: the OLD file hash disagrees on the same values (why this changed)")

  # block_rows is part of the contract, not a tuning knob. Assert the DEFAULT directly rather than
  # through a comparison: this fixture is 40 rows, so 512 and 256 both yield a single block and any
  # default above 40 would pass. That is the shape of a test whose fixture cannot reach the property
  # it names -- caught here by the assertion below going red on the first draft.
  check(identical(formals(fp_raster_content_sha256)$block_rows, 512L),
        "block_rows defaults to 512 -- changing it would invalidate every digest ever recorded")
  check(!identical(fp_raster_content_sha256(a, block_rows = 8L),
                   fp_raster_content_sha256(a, block_rows = 16L)),
        "premise: block_rows really does change the digest (sizes that actually split 40 rows)")

  # The serialization pin, exercised through the FUNCTION. digest() hashes R's serialized bytes and
  # `serializeVersion` is a base option any .Rprofile can set; version 3 embeds the native encoding
  # in the header, so an unpinned digest is locale- and R-version-dependent -- machine dependence,
  # in the one function that exists to remove it. Verified both ways: green as shipped, red with the
  # pin stripped from fp_raster_content_sha256().
  sv_before <- fp_raster_content_sha256(a)
  old_sv <- getOption("serializeVersion")
  options(serializeVersion = 3L)
  sv_after <- fp_raster_content_sha256(a)
  if (is.null(old_sv)) options(serializeVersion = NULL) else options(serializeVersion = old_sv)
  check(identical(sv_before, sv_after),
        "the digest is pinned to serializeVersion 2 -- a session option cannot move it")

  # --- The SpatRaster form (#65) --------------------------------------------------------------
  # flooded::fl_dem_aoi() returns the cropped DEM in memory, and until the step-2 cache (#122) it was
  # never written, so a path-only digest would have meant writing 6.5M cells out just to read them back -- putting an encoder back in
  # the path #64 removed. The premise is asserted INLINE: forcing the values into memory is what
  # makes this a different code path from reading the file, and if a future terra stops honouring
  # that, the premise fails and names the real cause rather than this passing for nothing.
  robj <- terra::rast(a); terra::values(robj) <- terra::values(robj)
  check(terra::inMemory(robj)[1] && !terra::inMemory(terra::rast(a))[1],
        "premise: one fixture is in memory and the other is file-backed (two real code paths)")
  check(identical(fp_raster_content_sha256(a), fp_raster_content_sha256(robj)),
        "the SpatRaster form AGREES with the path form (the #65 property)")
  check(!identical(fp_raster_content_sha256(robj), fp_raster_content_sha256(terra::rast(cc))),
        "must-fail: the object form still MOVES on a changed cell (it is not a constant)")

  # THE PRECONDITION, stated because the assertion above over-claimed without it. The two forms
  # agree when the file ROUND-TRIPS THE VALUES EXACTLY, and the Int8 fixture above cannot show that
  # is a condition rather than a law. Exercised on a float, which is what the DEM actually is:
  fa <- file.path(d, "f8.tif")
  rf <- terra::rast(nrows = 40, ncols = 50, xmin = 0, xmax = 500, ymin = 0, ymax = 400,
                    crs = "EPSG:3005")
  terra::values(rf) <- c(runif(terra::ncell(rf) - 2, 100, 900), NA, NaN)
  terra::writeRaster(rf, fa, overwrite = TRUE, datatype = "FLT8S")
  fobj <- terra::rast(fa); terra::values(fobj) <- terra::values(fobj)
  check(identical(fp_raster_content_sha256(fa), fp_raster_content_sha256(fobj)),
        "float: the two forms agree at FLT8S, where the file round-trips float64 exactly")
  # ... and where it does NOT round-trip, they legitimately differ. That is a LOSSY WRITE, not a
  # digest defect, and the distinction matters: the step-2 DEM cache writes FLT8S and refuses a write
  # that does not round-trip (#122), so this case cannot reach a record -- but the claim in
  # fp_provenance.R has to be true as written.
  f4 <- file.path(d, "f4.tif")
  terra::writeRaster(rf, f4, overwrite = TRUE, datatype = "FLT4S")
  check(!identical(fp_raster_content_sha256(f4), fp_raster_content_sha256(rf)),
        "must-fail: at FLT4S the file and the float64 object DIFFER -- the agreement has a precondition")

  # ONE absence contract across both forms. viol_coverage reads a path-form NA as "the writer
  # produced nothing", so the object form must not invent a second meaning for NA.
  check(is.na(fp_raster_content_sha256(NULL)), "NULL digests to NA (the object form's absence)")
  check(is.na(fp_raster_content_sha256(file.path(d, "nope.tif"))), "an absent path digests to NA")
  check(is.na(fp_raster_content_sha256(NA_character_)), "an NA path digests to NA, it does not error")

  unlink(d, recursive = TRUE)
  check(!dir.exists(d), "the fixture directory is cleaned up (on.exit would not have fired here)")
} else {
  bad("terra/digest unavailable -- the content-digest property was NOT checked (a skip is not a pass)")
}

# --- 5d. The two normalizations, with no raster and no GDAL --------------------------------------
# §5c proves the digest survives a different CONTAINER. It cannot prove either normalization is
# needed, because it reads both fixtures with the same terra in the same process, so the storage
# type never varies -- measured, BOTH lines could be deleted from fp_norm_block() and every §5c
# assertion still passed. The axis that matters is a property of the vectors, so assert it on
# vectors: `terra::readValues()` returns integer+NA_integer_ or double+NaN for the same cells
# depending on whether GDAL read the .aux.xml sidecar.
cat("\n5d. Value normalization (the lines the fix turns on)\n")
vi <- c(1L, 2L, NA_integer_, 4L)   # what readValues gives with the PAM sidecar suppressed
vd <- c(1,  2,  NaN,         4)    # ... and what it gives with the sidecar present

# The premise: these two are indistinguishable by every comparison except identical(). If this ever
# stops holding, the normalization is being tested against the wrong thing.
check(isTRUE(all.equal(vi, vd)), "premise: all.equal() cannot tell the two shapes apart")
check(sum(vi != vd, na.rm = TRUE) == 0, "premise: `!=` with na.rm cannot tell them apart")
check(sum(is.na(vi)) == sum(is.na(vd)), "premise: the NA counts are equal")

only_storage <- function(v) as.double(v)
check(!identical(only_storage(vi), only_storage(vd)),
      "must-fail: storage.mode() ALONE leaves NaN != NA_real_ (why the second line exists)")
check(identical(fp_norm_block(vi), fp_norm_block(vd)),
      "both normalizations together make the two shapes identical")
check(!identical(digest::digest(only_storage(vi), algo = "sha256", serializeVersion = 2L),
                 digest::digest(only_storage(vd), algo = "sha256", serializeVersion = 2L)),
      "must-fail: the half-normalized vectors DIGEST differently")
check(identical(digest::digest(fp_norm_block(vi), algo = "sha256", serializeVersion = 2L),
                digest::digest(fp_norm_block(vd), algo = "sha256", serializeVersion = 2L)),
      "fully normalized, they digest the same")

# The cast's own job, stated even though it is currently subsumed. With no missing values there is
# nothing for the NA line to assign -- so if the sentinel ever stops being a double, THIS is the
# pair that starts failing, and the assertion is here to be the one that names it.
check(!identical(digest::digest(c(1L, 2L, 3L), algo = "sha256", serializeVersion = 2L),
                 digest::digest(c(1, 2, 3), algo = "sha256", serializeVersion = 2L)),
      "premise: integer and double digest differently when there are no NAs at all")
check(identical(fp_norm_block(c(1L, 2L, 3L)), fp_norm_block(c(1, 2, 3))),
      "an all-present integer block normalizes to the same thing as its double twin")

# The FLOAT axis (#65). Everything above comes from an Int8 file, where the integer/double split is
# supplied by GDAL's PAM sidecar. The DEM digest reads Float32 with NaN nodata, which returns double
# either way -- so none of the premises above say anything about it, and a reader would assume they
# do. The operative line for a float raster is the SECOND one, and only the second.
check(identical(fp_norm_block(c(1, NaN, 3)), fp_norm_block(c(1, NA_real_, 3))),
      "float: NaN and NA_real_ collapse (the Float32 nodata case the DEM actually hits)")
check(!identical(only_storage(c(1, NaN, 3)), only_storage(c(1, NA_real_, 3))),
      "must-fail: without the collapse, a float NaN and NA_real_ still digest apart")
# THE ONE THAT WENT RED. `identical(-0, 0)` is TRUE, so the natural assumption is that a signed zero
# cannot reach the digest -- and it does, because digest() hashes serialized BYTES and the two zeros
# do not share them. Written as a premise, measured as a defect, fixed with a third line in
# fp_norm_block. Unreachable for the Int8 landcover; live for the float rasters #65 adds.
check(identical(-0, 0), "premise: R treats -0 and 0 as identical() VALUES (which is why this looked safe)")
check(!identical(digest::digest(only_storage(c(-0, 1)), algo = "sha256", serializeVersion = 2L),
                 digest::digest(only_storage(c(0, 1)), algo = "sha256", serializeVersion = 2L)),
      "must-fail: un-normalized, a signed zero DOES move the digest (why the third line exists)")
check(identical(digest::digest(fp_norm_block(c(-0, 1)), algo = "sha256", serializeVersion = 2L),
                digest::digest(fp_norm_block(c(0, 1)), algo = "sha256", serializeVersion = 2L)),
      "float: normalized, a signed zero does NOT move the digest")
# ... and the collapse must not have eaten the ability to see a real zero-vs-something change.
check(!identical(fp_norm_block(c(0, 1)), fp_norm_block(c(1e-12, 1))),
      "must-fail: the zero collapse does NOT swallow a near-zero value")

# The serialization pin is asserted in §5c, against the real function. Hand-pinning two digest()
# calls here and comparing them would only prove that two identical vectors digest identically --
# which §5d has already proved twice -- while `fp_raster_content_sha256()` itself went unexercised.
# Measured: that version of this check stayed GREEN with the pin stripped from the function.

# --- 5e. The table content digest (the network segment set) --------------------------------------
# fp_table_content_sha256 is the non-geometric sibling of the raster digest (#65). Everything here
# runs with no database, no GDAL and no raster -- it is a property of a data frame and a format.
cat("\n5e. Table content digest\n")
{
  K <- c("blue_line_key", "downstream_route_measure")
  V <- c("length_metre", "stream_order", "upstream_area_ha", "map_upstream")
  df <- data.frame(blue_line_key = c(3L, 1L, 2L),
                   downstream_route_measure = c(10.5, 0, 7.25),
                   length_metre = c(100.1, 200.2, 300.3),
                   stream_order = c(3L, 4L, 5L),
                   upstream_area_ha = c(1.5, 2.5, NA),   # NA on purpose: the render must be explicit
                   map_upstream = c(500, 600, 700))
  h <- fp_table_content_sha256(df, K, V)

  # The digest is a function of the SET, not of the order a query happened to return rows in.
  check(identical(h, fp_table_content_sha256(df[c(3, 1, 2), ], K, V)),
        "row order does NOT move the digest (it is a set, not a sequence)")

  # ... and it must still be able to fail, in every direction that is a real change.
  check(!identical(h, fp_table_content_sha256(
          transform(df, length_metre = length_metre + 1e-5), K, V)),
        "must-fail: a 1e-5 m length change MOVES the digest")
  check(!identical(h, fp_table_content_sha256(df[1:2, ], K, V)),
        "must-fail: a DROPPED segment MOVES the digest")
  check(!identical(h, fp_table_content_sha256(rbind(df, df[1, ]), K, V)),
        "must-fail: an ADDED segment MOVES the digest")
  check(!identical(h, fp_table_content_sha256(
          transform(df, upstream_area_ha = upstream_area_ha * 2), K, V)),
        "must-fail: a changed upstream_area_ha MOVES it (it feeds the VCA, so it is not decoration)")
  check(!identical(h, fp_table_content_sha256(df, K, V[1:2])),
        "must-fail: a different COLUMN SET digests differently (the header carries it)")

  # An empty table is a real answer -- a species modelled nowhere in the group -- and must be
  # distinguishable from a one-row table, not collapse to the digest of an empty string.
  check(!identical(fp_table_content_sha256(df[0, ], K, V),
                   fp_table_content_sha256(df[1, ], K, V)),
        "an EMPTY table digests distinguishably from a one-row table")

  # `options(scipen)` decides whether a large number renders in scientific notation, so a digest
  # built with paste()/as.character() would depend on a .Rprofile -- the same class as the
  # serializeVersion trap in 5c. Exercised in BOTH directions: the naive render really does move,
  # and the shipped one does not.
  # NOT on.exit(): this is the top level of a script, so the handler would be registered against
  # the global environment and never called -- the same trap 5c documents. Restored explicitly
  # below. -9 rather than -10 because R clamps the range and warns.
  old <- getOption("scipen")
  big <- data.frame(blue_line_key = 1.23e15, downstream_route_measure = 0,
                    length_metre = 1, stream_order = 1L, upstream_area_ha = 1, map_upstream = 1)
  options(scipen = -9); naive_a <- as.character(big$blue_line_key); hb <- fp_table_content_sha256(big, K, V)
  options(scipen = 100);  naive_b <- as.character(big$blue_line_key); hc <- fp_table_content_sha256(big, K, V)
  options(scipen = old)
  check(!identical(naive_a, naive_b),
        sprintf("premise: as.character() IS scipen-dependent (%s vs %s)", naive_a, naive_b))
  check(identical(hb, hc), "the digest is scipen-immune (sprintf, never as.character)")

  # The ordering is radix, i.e. C-locale, so two machines with different LC_COLLATE cannot sort the
  # same rows differently. Currently DEFENSIVE rather than reachable -- every key column renders to
  # digits under "%.6f", and digits collate identically in every locale. The premise below pins why
  # the argument is there, so nobody deletes it as noise.
  check(!identical(order(c("a", "B", "b"), method = "radix"),
                   order(c("a", "B", "b"), method = "auto")) ||
          identical(Sys.getenv("LC_COLLATE"), "C"),
        "premise: radix and locale ordering CAN disagree (why method = 'radix' is pinned)")

  # An NA renders as the literal "NA", never as an empty string -- otherwise a missing
  # upstream_area_ha and a zero-length one would be indistinguishable.
  na1 <- fp_table_content_sha256(transform(df, upstream_area_ha = c(1.5, 2.5, NA)), K, V)
  na2 <- fp_table_content_sha256(transform(df, upstream_area_ha = c(1.5, 2.5, 0)), K, V)
  check(!identical(na1, na2), "an NA value is distinguishable from a zero")

  # A DUPLICATE composite key, and it is not hypothetical: uniqueness is measured on ONE area, which
  # is the unrepresentative-sample shape CLAUDE.md warns about for a key numbered per group. Sorting
  # by the key alone left ties in whatever order the query returned them -- and 01's SELECT has no
  # ORDER BY -- so the digest was a function of DATABASE ROW ORDER. Sorting the whole line removes
  # the need to be right about uniqueness at all.
  dup <- data.frame(blue_line_key = c(1L, 1L), downstream_route_measure = c(0, 0),
                    length_metre = c(10, 20), stream_order = c(3L, 4L),
                    upstream_area_ha = c(1, 2), map_upstream = c(5, 6))
  check(anyDuplicated(paste(dup$blue_line_key, dup$downstream_route_measure)) > 0,
        "premise: the fixture really does carry a duplicate composite key")
  check(identical(fp_table_content_sha256(dup, K, V),
                  fp_table_content_sha256(dup[2:1, ], K, V)),
        "row order does not move the digest even when the KEY is duplicated")
  check(!identical(fp_table_content_sha256(dup, K, V),
                   fp_table_content_sha256(transform(dup, length_metre = c(10, 21)), K, V)),
        "must-fail: ... and duplicate keys do not make it blind to a changed value")

  # A text column is REFUSED, not rendered by a second branch. RPostgres' `bigint=` has four modes
  # and one of them is "character", so a connection setting could otherwise take the other arm and
  # move the digest with no data change and nothing to see.
  chr <- transform(df, blue_line_key = as.character(blue_line_key))
  check(tryCatch({ fp_table_content_sha256(chr, K, V); FALSE },
                 error = function(e) grepl("not numeric", conditionMessage(e))),
        "must-fail: a text column IS refused (a driver setting must not pick the rendering)")

  # The HEADER, and the one case it uniquely buys. Both checks above pass without it -- a different
  # column set already produces different LINES. What only the header catches is two column sets
  # whose rendered lines are IDENTICAL, which is what happens when the swapped columns carry the
  # same values. Measured: without the `cols=` header these two digest the same.
  same_vals <- data.frame(blue_line_key = 1L, downstream_route_measure = 0,
                          length_metre = 7, stream_order = 7L,
                          upstream_area_ha = 7, map_upstream = 7)
  check(identical(fmt_probe <- c(same_vals$length_metre, same_vals$stream_order), c(7, 7)),
        "premise: the two columns being swapped carry identical values")
  check(!identical(fp_table_content_sha256(same_vals, K, c("length_metre", "stream_order")),
                   fp_table_content_sha256(same_vals, K, c("stream_order", "length_metre"))),
        "two column sets with IDENTICAL rendered values digest apart (only the header sees this)")
}

# --- 5f. The written raster CONTAINER carries nothing that describes something else (#83) --------
# The property: a raster written through fp_rast_write() has no dataset-level metadata beyond the
# allowlist, whatever the writing terra would have carried into it. Step 3's classified rasters come
# off a gdalcubes NetCDF cube, and on terra 1.9.11 that cube's CF attributes ride into TIFF tag
# 42112 -- 30 of them, two contradicting the raster (data#type = float64 on a Byte file) and one
# carrying the producing session's /tmp path -- from where stac_floodplains_bc's CreateCopy takes
# them into the published COGs. fp_raster_content_sha256() is deliberately container-invariant
# (#64), so nothing else in this suite can see it.
#
# THE FIXTURE MUST SET THE TAGS EXPLICITLY, and that is not a convenience. On terra 1.9.34
# rast(<.nc>) yields no tags at all -- the divergence is on the READ side -- so a fixture built by
# reading a real cube would carry nothing, the strip would be a no-op, and every assertion below
# would pass against a deleted implementation. The explicitly-set route is the only one that
# reaches the failure mode on this machine, and 5c already establishes inline that terra writes
# what it is given.
#
# The reader is sf/GDAL, never terra::metags(). terra is the library under suspicion; a guard that
# asks it whether it wrote metadata shares its blind spot exactly where the answer matters.
cat("\n5f. The written raster container carries only the allowlist (#83)\n")
if (!(requireNamespace("terra", quietly = TRUE) && requireNamespace("sf", quietly = TRUE) &&
      requireNamespace("jsonlite", quietly = TRUE))) {
  bad("terra/sf/jsonlite unavailable -- the raster container was NOT checked (a skip is not a pass)")
} else {
  d <- file.path(tempdir(), paste0("fp_rast_tags_", Sys.getpid()))
  dir.create(d, showWarnings = FALSE, recursive = TRUE)

  # The REAL names, not a hand-picked subset: all seven prefix families measured on
  # data/necr/rasters/ch_ff04/classified_2017.tif, including the two that contradict the raster.
  gc_tags <- c("NC_GLOBAL#source" = "gdalcubes 0.3.2", "NC_GLOBAL#Conventions" = "CF-1.6",
               "NC_GLOBAL#process_graph" = '{"file": "/tmp/RtmpXXXX/fileYYYY.db"}',
               "NETCDF_DIM_EXTRA" = "{time}", "crs#spatial_ref" = "PROJCS[...]",
               "data#type" = "float64", "data#_FillValue" = "nan",
               "time#units" = "years since 2017-01-01T00:00:00", "x#axis" = "X", "y#axis" = "Y")

  mk <- function() {
    r <- terra::rast(nrows = 20, ncols = 20, xmin = 0, xmax = 200, ymin = 0, ymax = 200,
                     crs = "EPSG:3005")
    terra::values(r) <- rep(1:5, length.out = 400)
    terra::metags(r) <- gc_tags
    r
  }
  dirty <- file.path(d, "dirty.tif"); clean <- file.path(d, "clean.tif")

  # PREMISE, asserted rather than inherited: an unstripped write really does land the tags. If a
  # future terra stops writing them the property below passes for nothing, and this line goes red
  # first, naming the real cause.
  terra::writeRaster(mk(), dirty, overwrite = TRUE, datatype = "INT1U")
  stray_dirty <- fp_rast_stray_tags(dirty)
  check(length(stray_dirty) == length(gc_tags),
        sprintf("premise: an UNSTRIPPED write lands all %d tags (got %d)",
                length(gc_tags), length(stray_dirty)))
  check(all(names(gc_tags) %in% stray_dirty),
        "premise: and they come back by NAME, so a failure can say which tag it found")

  # The property. WRAPPED, because fp_rast_write() stops by design: an uncaught stop() here aborts
  # the whole script, so a broken strip would take sections 6 and 7 down with it and read as a
  # crash rather than as this property failing. Measured while restoring the defect -- the guard
  # fired correctly and the suite reported nothing else. Catch it, record it as a FAIL, carry on.
  wrote <- tryCatch({ fp_rast_write(mk(), clean, overwrite = TRUE, datatype = "INT1U"); "" },
                    error = function(e) conditionMessage(e))
  check(identical(wrote, ""),
        if (nzchar(wrote)) paste("fp_rast_write() REFUSED its own write:", wrote)
        else "fp_rast_write() completes without tripping its own guard")
  check(file.exists(clean) && length(fp_rast_stray_tags(clean)) == 0,
        "fp_rast_write() leaves NO tag outside the allowlist")

  # ... and the file it leaves is the one the clean areas already carry, not a third thing. A strip
  # that also removed AREA_OR_POINT would pass the line above and make every repaired raster differ
  # from bulk and lnth in the other direction.
  all_clean <- local({
    if (!file.exists(clean)) return(NA_character_)
    md <- jsonlite::fromJSON(sf::gdal_utils("info", clean, options = c("-json"), quiet = TRUE),
                             simplifyVector = FALSE)$metadata
    i <- which(names(md) == ""); if (length(i)) sort(names(md[[i[1]]])) else character(0)
  })
  check(identical(all_clean, "AREA_OR_POINT"),
        sprintf("the written container is exactly AREA_OR_POINT (got {%s})",
                paste(all_clean, collapse = ",")))

  # MUST-FAIL, and it has to run THROUGH fp_rast_write. An earlier version of this arm wrote
  # unstripped with terra::writeRaster(), read the tags back and raised its own error -- which pins
  # fp_rast_stray_tags() and not the refusal. Measured: gutting fp_rast_write()'s guard body left
  # this section 14/14 green, including the line calling itself a must-fail. That is the sharpest
  # version of the problem, because CLAUDE.md and findings.md both nominate the refusal as the thing
  # carrying the assurance on a machine where the strip is a no-op -- so the one line said to be
  # load-bearing was the one line this section could not see disappear.
  #
  # SIMULATE THE REAL FAILURE MODE: a terra that ignores the strip. fp_rast_write() resolves
  # fp_rast_strip_tags() by name at call time, so replacing it with identity for one call makes the
  # written file carry its tags exactly as terra 1.9.11 would, and the refusal must fire.
  strip_real <- fp_rast_strip_tags
  fp_rast_strip_tags <<- function(r) r                       # a strip that does not take
  msg <- tryCatch({ fp_rast_write(mk(), dirty, overwrite = TRUE, datatype = "INT1U"); "" },
                  error = function(e) conditionMessage(e))
  fp_rast_strip_tags <<- strip_real
  check(grepl("outside the allowlist", msg, fixed = TRUE) &&
        grepl(paste0("with ", length(gc_tags), " metadata tag"), msg, fixed = TRUE),
        "must-fail: fp_rast_write() REFUSES when the strip does not take (the refusal can fire)")
  # ... and the refusal must not be silent about WHICH tag it found -- a count sends the operator
  # back to gdalinfo to learn something the guard already knew. Asserted as "at least one of the
  # fixture's names appears", not as a specific name: the message truncates to the first three of a
  # sorted vector, and `sort()` on mixed-case names is locale-dependent (measured, the same three
  # tags order differently under different collations). Naming one would be an assertion about the
  # locale wearing the costume of an assertion about the message.
  check(any(vapply(names(gc_tags), grepl, logical(1), x = msg, fixed = TRUE)) &&
        grepl("terra ", msg, fixed = TRUE),
        "must-fail: and the refusal names a tag and the terra that wrote it")
  # The premise for that simulation: with the real strip restored, the same write succeeds. Without
  # this, a fp_rast_write() that refused EVERYTHING would pass the arm above.
  msg_ok <- tryCatch({ fp_rast_write(mk(), dirty, overwrite = TRUE, datatype = "INT1U"); "" },
                     error = function(e) conditionMessage(e))
  check(identical(msg_ok, ""),
        "premise: with the real strip restored the same write succeeds (the guard is not blanket)")

  # THE EMPTY CASE, which is the common one and is not reachable from any file on disk -- every
  # raster already written carries AREA_OR_POINT. terra returns NULL, not a 0-row frame, from
  # metags() when there are no tags, and `metags(r) <- NULL` then errors; on this machine
  # rast(<gdalcubes .nc>) yields exactly that raster, so an unguarded strip aborts step 3 on every
  # area here while working fine on the machine that needed it.
  bare <- terra::rast(nrows = 4, ncols = 4, crs = "EPSG:3005"); terra::values(bare) <- 1:16
  check(is.null(terra::metags(bare)),
        "premise: terra::metags() on a tag-free raster is NULL, not a 0-row frame")
  check(tryCatch({ fp_rast_strip_tags(bare); TRUE }, error = function(e) FALSE),
        "fp_rast_strip_tags() does not error on a raster that has no tags")
  z <- file.path(d, "bare.tif")
  check(tryCatch({ fp_rast_write(bare, z, overwrite = TRUE, datatype = "INT1U"); TRUE },
                 error = function(e) FALSE),
        "fp_rast_write() round-trips a tag-free raster (the step-3 path where terra adds no tags)")

  # NEGATIVE CONTROL. A guard that refuses correct files is the other failure direction, and this
  # one has two live ways in: IMAGE_STRUCTURE (GDAL describing its own encoding) and the band-level
  # DATE_TIME / STATISTICS_* that terra writes onto every raster in data/, clean and dirty alike.
  # Reading either domain fires on every correct file in the repo.
  if (file.exists(clean)) {
    band_md <- jsonlite::fromJSON(sf::gdal_utils("info", clean, options = c("-json"), quiet = TRUE),
                                  simplifyVector = FALSE)
    check("IMAGE_STRUCTURE" %in% names(band_md$metadata),
          "premise: IMAGE_STRUCTURE really is present on the file just written")
    check(!any(c("COMPRESSION", "INTERLEAVE") %in% fp_rast_stray_tags(clean)),
          "negative control: IMAGE_STRUCTURE is NOT flagged")
  } else {
    bad("negative control NOT run -- the clean fixture was never written (a skip is not a pass)")
  }

  # A PAM SIDECAR MUST NOT MAKE A CLEAN FILE READ AS DIRTY. GDAL merges a dataset-level <Metadata>
  # block from a .aux.xml into the default domain, and GDAL writes that sidecar as a side effect of
  # anyone opening the raster (CLAUDE.md, #64). Unguarded, opening a published raster in QGIS makes
  # it report dirty -- and raster_strip-tags.R rewrites the TIFF, which cannot remove a sidecar tag,
  # so the file would be "repaired" and report dirty again forever. The premise arm proves the
  # sidecar is genuinely visible to GDAL, so this is not asserting something that could never happen.
  if (file.exists(clean)) {
    aux <- paste0(clean, ".aux.xml")
    writeLines(c("<PAMDataset>", "  <Metadata>",
                 "    <MDI key=\"TIFFTAG_SOFTWARE\">QGIS</MDI>", "  </Metadata>",
                 "</PAMDataset>"), aux)
    seen_with_pam <- local({
      old_pam <- Sys.getenv("GDAL_PAM_ENABLED", unset = NA)
      Sys.setenv(GDAL_PAM_ENABLED = "YES")
      on.exit(if (is.na(old_pam)) Sys.unsetenv("GDAL_PAM_ENABLED")
              else Sys.setenv(GDAL_PAM_ENABLED = old_pam), add = TRUE)
      md <- jsonlite::fromJSON(sf::gdal_utils("info", clean, options = c("-json"), quiet = TRUE),
                               simplifyVector = FALSE)$metadata
      i <- which(names(md) == ""); if (length(i)) names(md[[i[1]]]) else character(0)
    })
    check("TIFFTAG_SOFTWARE" %in% seen_with_pam,
          "premise: a sidecar's dataset <Metadata> IS merged into the default domain by GDAL")
    check(length(fp_rast_stray_tags(clean)) == 0,
          "a PAM sidecar does not make a clean raster report dirty (the guard reads the TIFF)")
    unlink(aux)
  }

  # ABSENCE IS NOT CLEANLINESS. Returning character(0) for a missing file would make every caller
  # read a failed write as a pass.
  check(tryCatch({ fp_rast_stray_tags(file.path(d, "nope.tif")); FALSE },
                 error = function(e) grepl("does not exist", conditionMessage(e))),
        "must-fail: an ABSENT file errors rather than reporting clean")

  unlink(d, recursive = TRUE)
}

# --- 5g. A raster newer than its run stamp, and the re-stamp that repairs it (#126) ----------------
# PR #85 rewrote necr's and kotl's classified rasters in place and left landcover.run.datetime_utc
# behind them. stac_floodplains_bc's fp_prov_rasters_current() then refused to stage both, and the
# first place that noticed was the publish layer -- nothing here compared a raster's mtime with its
# stamp. fp_prov_late_rasters() is that comparison, by the publish guard's own rule (classified +
# transition, mtime floored to the second); fp_prov_restamp() moves the stamp and nothing else.
# Only mtimes matter to the first half, so the "rasters" are text files.
cat("\n5g. Rasters newer than their run stamp, and the re-stamp (#126)\n")
local({
  cfg <- fixture_cfg()
  stamp <- "2026-09-01T00:00:00Z"
  t0 <- as.POSIXct(stamp, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  rd <- file.path(cfg$dir_out, "rasters", "co_ff04")
  dir.create(rd, recursive = TRUE, showWarnings = FALSE)
  cl <- file.path(rd, c("classified_2017.tif", "classified_2023.tif"))
  tr <- file.path(rd, "transition.tif")
  other <- c(paste0(cl[1], ".aux.xml"), file.path(cfg$dir_out, "floodplain_co_ff04.tif"))
  for (f in c(cl, tr, other)) writeLines("x", f)
  ent <- list(run = list(datetime_utc = stamp))
  late <- function() basename(fp_prov_late_rasters(cfg$dir_out, "co_ff04", ent))

  invisible(Sys.setFileTime(c(cl, tr, other), t0 - 15))
  check(length(late()) == 0, "rasters written before their stamp are not late")
  invisible(Sys.setFileTime(cl[1], t0 + 0.9))
  check(length(late()) == 0, "a raster from the stamp's own second is the record's own raster")
  invisible(Sys.setFileTime(other, t0 + 3 * 3600))
  check(length(late()) == 0,
        "a late sidecar or floodplain raster is not counted (the publish guard does not stage them)")
  invisible(Sys.setFileTime(cl[2], t0 + 3 * 3600))
  check(identical(late(), "classified_2023.tif"), "must-fail: a classified raster past the stamp IS late")
  invisible(Sys.setFileTime(tr, t0 + 1))
  check(identical(late(), c("classified_2023.tif", "transition.tif")),
        "must-fail: transition.tif one second past the stamp IS late")
  for (bad_ent in list(list(run = list()), list(run = list(datetime_utc = "2026-09-01")))) {
    check(tryCatch({ fp_prov_late_rasters(cfg$dir_out, "co_ff04", bad_ent); FALSE },
                   error = function(e) grepl("parseable", conditionMessage(e))),
          sprintf("must-fail: an unparseable stamp (%s) errors rather than reporting nothing late",
                  deparse(bad_ent$run$datetime_utc %||% "absent")))
  }

  # fp_prov_restamp(): the run block moves, nothing else does.
  g <- good_prov()
  g$landcover$co_ff04$composition <- list(inputs = list(a = 1L), inputs_hash = "sha256:dd",
                                          run = list(datetime_utc = "2026-10-02T00:00:00Z"))
  fp_prov_write(cfg, g)
  # identical() on the objects, not a hash: the JSON writes 2017L and 2017 alike (measured -- the
  # integer->double arm below passed through fp_prov_hash()).
  sans_run <- function(p) { p$landcover$co_ff04$run <- NULL; p }
  read <- function() fp_prov_read(cfg)
  p0 <- read()
  rep1 <- list(kind = "container_strip", issue = 83L, files = list("classified_2023.tif"))
  suppressMessages(fp_prov_restamp(cfg, "co_ff04", "2026-09-01T03:00:00Z", rep1))
  p1 <- read()
  r1 <- p1$landcover$co_ff04$run
  check(identical(r1$datetime_utc, "2026-09-01T03:00:00Z"), "re-stamp moves run$datetime_utc")
  check(length(r1$repairs) == 1 && identical(r1$repairs[[1]]$previous_datetime_utc, stamp) &&
          identical(r1$repairs[[1]]$datetime_utc, "2026-09-01T03:00:00Z") &&
          identical(r1$repairs[[1]]$kind, "container_strip"),
        "re-stamp records the repair with the stamp it replaced")
  check(identical(r1$toolchain, p0$landcover$co_ff04$run$toolchain),
        "re-stamp keeps the step-3 run's toolchain")
  check(identical(sans_run(p0), sans_run(p1)),
        "re-stamp leaves everything outside the entry's run byte-identical (hashes, composition, other sections)")
  # The comparator above must be able to go red, or it is decoration.
  dmg <- p1; dmg$landcover$co_ff04$composition$inputs_hash <- "sha256:ee"
  check(!identical(sans_run(p1), sans_run(dmg)),
        "must-fail: a write that also moved the composition sibling IS seen by the comparison")
  dmg <- p1; dmg$landcover$co_ff04$inputs$years <- list(2017, 2023)
  check(!identical(sans_run(p1), sans_run(dmg)),
        "must-fail: an integer becoming a double inside inputs IS seen by the comparison")

  suppressMessages(fp_prov_restamp(cfg, "co_ff04", "2026-09-02T00:00:00Z",
                                   list(kind = "container_strip", issue = 83L)))
  r2 <- read()$landcover$co_ff04$run
  check(length(r2$repairs) == 2 && identical(r2$repairs[[1]], r1$repairs[[1]]) &&
          identical(r2$repairs[[2]]$previous_datetime_utc, "2026-09-01T03:00:00Z"),
        "a second repair APPENDS, keeping the first")

  refuses <- function(dt, key = "co_ff04", why) {
    before <- unname(tools::md5sum(fp_prov_path(cfg)))
    hit <- tryCatch({ suppressMessages(fp_prov_restamp(cfg, key, dt, list(kind = "x"))); FALSE },
                    error = function(e) grepl(why, conditionMessage(e)))
    isTRUE(hit) && identical(before, unname(tools::md5sum(fp_prov_path(cfg))))
  }
  check(refuses("2026-09-01T12:00:00Z", why = "not later"),
        "must-fail: an EARLIER stamp is refused and nothing is written")
  check(refuses("2026-09-02T00:00:00Z", why = "not later"),
        "must-fail: the SAME stamp is refused (a stamp only moves forward)")
  check(refuses("2026-09-03", why = "is not"), "must-fail: a stamp not in the UTC format is refused")
  check(refuses("2026-09-03T00:00:00Z", key = "ch_ff06", why = "no landcover"),
        "must-fail: a missing entry is refused")

  # Step 2 re-run after step 3: the rasters are masked to the old floodplain, and moving the stamp
  # past the floodplain's would switch off fp_composition.R's only check for exactly that.
  fp_later <- read(); fp_later$floodplain$co_ff04$run$datetime_utc <- "2026-09-01T06:00:00Z"
  fp_prov_write(cfg, fp_later)
  check(refuses("2026-09-03T00:00:00Z", why = "OLD floodplain"),
        "must-fail: a re-stamp past a step-2 re-run is refused (compared with the STEP-3 time, not an earlier repair's)")
  fp_later$floodplain$co_ff04$run$datetime_utc <- "2026-08-31"
  fp_prov_write(cfg, fp_later)
  check(refuses("2026-09-03T00:00:00Z", why = "floodplain.*parseable"),
        "must-fail: an unparseable floodplain stamp refuses rather than reading as 'no floodplain'")
  fp_later$floodplain$co_ff04$run$datetime_utc <- "2026-08-31T00:00:00Z"
  fp_prov_write(cfg, fp_later)

  # A MUTANT helper that also edits `inputs` on its way to the write. The on-disk comparison inside
  # fp_prov_restamp() is the only thing that can catch it, so this is the arm that shows it can fire,
  # and that it puts the original bytes back.
  mutant <- fp_prov_restamp
  src <- paste(deparse(body(mutant)), collapse = "\n")
  check(grepl("fp_prov_write(cfg, upd)", src, fixed = TRUE),
        "premise: the mutation site exists in fp_prov_restamp()")
  body(mutant) <- parse(text = sub("fp_prov_write(cfg, upd)",
    "{ upd$landcover[[key]]$inputs$years <- list(1999L); fp_prov_write(cfg, upd) }",
    src, fixed = TRUE))[[1]]
  before <- unname(tools::md5sum(fp_prov_path(cfg)))
  hit <- tryCatch({ suppressMessages(mutant(cfg, "co_ff04", "2026-09-05T00:00:00Z", list(kind = "x"))); FALSE },
                  error = function(e) grepl("restored", conditionMessage(e)))
  check(isTRUE(hit) && identical(before, unname(tools::md5sum(fp_prov_path(cfg)))),
        "must-fail: a re-stamp that also moves `inputs` IS caught on disk and the file restored")
  unlink(cfg$dir_out, recursive = TRUE)
})

# --- 5g2. An in-place repair of a landcover entry's outputs (#53) -------------------------------
# gpkg_backfill-split.R adds the outside patch pieces, so outputs.transition_patches moves while the
# rasters and every input stay the step-3 run's. fp_prov_set_outputs() moves outputs, outputs_hash
# and run.repairs and nothing else, verified on disk.
cat("\n5g2. Repairing a landcover entry's outputs in place (#53)\n")
local({
  cfg <- fixture_cfg()
  g <- good_prov()
  g$landcover$co_ff04$outputs <- list(transition_content_sha256 = "sha256:01", transition_patches = 10L,
                                      transition_raster = "transition.tif")
  g$landcover$co_ff04$outputs_hash <- fp_prov_hash(g$landcover$co_ff04$outputs)
  g$landcover$co_ff04$run$datetime_utc <- "2026-09-01T00:00:00Z"
  fp_prov_write(cfg, g)
  read <- function() fp_prov_read(cfg)
  md5 <- function() unname(tools::md5sum(fp_prov_path(cfg)))
  sans <- function(p) { e <- p$landcover$co_ff04; e$outputs <- NULL; e$outputs_hash <- NULL
                        e$run$repairs <- NULL; p$landcover$co_ff04 <- e; p }
  p0 <- read()
  rep <- list(kind = "wsg_split", issue = 53L)
  suppressMessages(fp_prov_set_outputs(cfg, "co_ff04", list(transition_patches = 12L), rep))
  p1 <- read(); e1 <- p1$landcover$co_ff04
  check(identical(e1$outputs$transition_patches, 12L) &&
          identical(e1$outputs_hash, fp_prov_hash(e1$outputs)) &&
          !identical(e1$outputs_hash, p0$landcover$co_ff04$outputs_hash),
        "the outputs field moves and outputs_hash is re-derived from the new outputs")
  r <- e1$run$repairs
  check(length(r) == 1 && identical(r[[1]]$kind, "wsg_split") &&
          identical(r[[1]]$previous_outputs$transition_patches, 10L) &&
          identical(r[[1]]$previous_datetime_utc, "2026-09-01T00:00:00Z") &&
          identical(e1$run$datetime_utc, "2026-09-01T00:00:00Z"),
        "the repair is recorded with the value it replaced; run$datetime_utc (the rasters' time) stays")
  check(identical(sans(p0), sans(p1)),
        "everything outside outputs, outputs_hash and run.repairs is unchanged (inputs_hash among it)")
  m <- md5()
  suppressMessages(fp_prov_set_outputs(cfg, "co_ff04", list(transition_patches = 12L), rep))
  check(identical(m, md5()) && length(read()$landcover$co_ff04$run$repairs) == 1,
        "an update that changes nothing writes nothing and records no repair (idempotent)")
  refuses <- function(expr, why) {
    m <- md5()
    hit <- tryCatch({ suppressMessages(force(expr)); FALSE }, error = function(e) grepl(why, conditionMessage(e)))
    isTRUE(hit) && identical(m, md5())
  }
  check(refuses(fp_prov_set_outputs(cfg, "co_ff04", list(transition_pieces = 1L), rep), "has no"),
        "must-fail: a field outputs does not have is refused and nothing is written")
  check(refuses(fp_prov_set_outputs(cfg, "ch_ff06", list(transition_patches = 1L), rep), "no landcover"),
        "must-fail: a missing entry is refused")
  bad <- read(); bad$landcover$co_ff04$outputs_hash <- "sha256:stale"; fp_prov_write(cfg, bad)
  check(refuses(fp_prov_set_outputs(cfg, "co_ff04", list(transition_patches = 13L), rep), "re-derive"),
        "must-fail: an outputs_hash that does not re-derive from its outputs is refused")
  fp_prov_write(cfg, p1)
  mutant <- fp_prov_set_outputs
  src <- paste(deparse(body(mutant)), collapse = "\n")
  check(grepl("fp_prov_write(cfg, upd)", src, fixed = TRUE), "premise: the mutation site exists in fp_prov_set_outputs()")
  body(mutant) <- parse(text = sub("fp_prov_write(cfg, upd)",
    "{ upd$landcover[[key]]$inputs$years <- list(1999L); fp_prov_write(cfg, upd) }", src, fixed = TRUE))[[1]]
  check(refuses(mutant(cfg, "co_ff04", list(transition_patches = 14L), rep), "restored"),
        "must-fail: a repair that also moves `inputs` IS caught on disk and the file restored")
  unlink(cfg$dir_out, recursive = TRUE)
})

# fp_prov_reconcile_late(): what raster_strip-tags.R runs. Real rasters this time, because the
# re-stamp is conditional on each late file re-deriving to its recorded content digest.
if (requireNamespace("terra", quietly = TRUE)) local({
  cfg <- fixture_cfg()
  rd <- file.path(cfg$dir_out, "rasters", "co_ff04")
  dir.create(rd, recursive = TRUE, showWarnings = FALSE)
  mk <- function(v, tags = NULL) {
    r <- terra::rast(nrows = 10, ncols = 10, xmin = 0, xmax = 100, ymin = 0, ymax = 100,
                     crs = "EPSG:3005")
    terra::values(r) <- rep(v, length.out = 100)
    if (length(tags)) terra::metags(r) <- tags
    r
  }
  f17 <- file.path(rd, "classified_2017.tif"); f23 <- file.path(rd, "classified_2023.tif")
  ftr <- file.path(rd, "transition.tif")
  terra::writeRaster(mk(1:5), f17, overwrite = TRUE, datatype = "INT1U")
  terra::writeRaster(mk(2:6), f23, overwrite = TRUE, datatype = "INT1U")
  terra::writeRaster(mk(0:3), ftr, overwrite = TRUE, datatype = "INT4S")
  stamp <- "2026-09-01T00:00:00Z"
  t0 <- as.POSIXct(stamp, format = "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")
  g <- good_prov()
  g$landcover$co_ff04$inputs$classified_content_sha256 <-
    list(`2017` = fp_raster_content_sha256(f17), `2023` = fp_raster_content_sha256(f23))
  g$landcover$co_ff04$outputs$transition_content_sha256 <- fp_raster_content_sha256(ftr)
  g$landcover$co_ff04$run$datetime_utc <- stamp
  reset <- function(prov = g) {
    fp_prov_write(cfg, prov)
    invisible(Sys.setFileTime(c(f17, f23, ftr), t0 - 60))
  }
  md5 <- function() unname(tools::md5sum(fp_prov_path(cfg)))
  rec <- function(...) suppressMessages(fp_prov_reconcile_late(cfg, "co_ff04", ...))
  run_of <- function() fp_prov_read(cfg)$landcover$co_ff04$run

  reset()
  check(identical(rec()$status, "current"), "reconcile: nothing late -> current, nothing written")

  # Forward path: this invocation repaired f23 at t0 + 3h.
  late_t <- t0 + 3 * 3600 + 0.75
  invisible(Sys.setFileTime(f23, late_t))
  m <- md5(); r <- rec(repaired = f23, dry = TRUE)
  check(identical(r$status, "would_restamp") && identical(r$stamp, "2026-09-01T03:00:00Z") &&
          identical(m, md5()), "reconcile DRY: reports the floored stamp and writes nothing")
  r <- rec(repaired = f23)
  ru <- run_of()
  check(identical(r$status, "restamp") && identical(ru$datetime_utc, "2026-09-01T03:00:00Z"),
        "reconcile: a repaired, digest-matching late raster re-stamps to its FLOORED mtime")
  check(length(ru$repairs) == 1 &&
          identical(ru$repairs[[1]][["toolchain"]][["gdal_terra"]], terra::gdal()) &&
          identical(unlist(ru$repairs[[1]]$files), "classified_2023.tif") &&
          identical(ru$repairs[[1]]$issue, 83L),
        "reconcile: the forward repair records its files (as a list) and TERRA's GDAL, which wrote them")
  m <- md5()
  check(identical(rec(repaired = f23)$status, "current") && identical(m, md5()),
        "reconcile: a second run is a no-op (file md5 unchanged)")

  # Late but NOT repaired by this invocation: refused, unless backfill and clean.
  reset(); invisible(Sys.setFileTime(f23, late_t)); m <- md5()
  r <- rec()
  check(identical(r$status, "refused") && grepl("BACKFILL=1", r$reason) && identical(m, md5()),
        "must-fail: a late raster this run did not repair is refused without backfill")
  r <- rec(backfill = TRUE)
  ru <- run_of()
  check(identical(r$status, "restamp") && isTRUE(ru$repairs[[1]][["backfilled"]]) &&
          is.null(ru$repairs[[1]][["toolchain"]]) && !is.null(ru$repairs[[1]][["backfilled_utc"]]),
        "reconcile BACKFILL: re-stamps, and records that the repair's toolchain is unknown")

  # A backfill over a file that still carries stray tags was never repaired.
  reset()
  terra::writeRaster(mk(2:6, tags = c("NC_GLOBAL#source" = "gdalcubes 0.3.2")), f23,
                     overwrite = TRUE, datatype = "INT1U")
  check(length(fp_rast_stray_tags(f23)) > 0, "premise: the planted tag is seen as stray")
  check(identical(fp_raster_content_sha256(f23), g$landcover$co_ff04$inputs$classified_content_sha256$`2023`),
        "premise: the tagged rewrite keeps the content digest (only the container differs)")
  invisible(Sys.setFileTime(f23, late_t)); m <- md5()
  r <- rec(backfill = TRUE)
  check(identical(r$status, "refused") && grepl("stray tags", r$reason) && identical(m, md5()),
        "must-fail: a backfill over a still-tagged raster is refused")
  terra::writeRaster(mk(2:6), f23, overwrite = TRUE, datatype = "INT1U")

  # Content moved: refused even when this run "repaired" it.
  reset(); terra::writeRaster(mk(3:7), f17, overwrite = TRUE, datatype = "INT1U")
  invisible(Sys.setFileTime(c(f17, f23, ftr), c(late_t, t0 - 60, t0 - 60))); m <- md5()
  r <- rec(repaired = f17)
  check(identical(r$status, "refused") && grepl("CONTENT moved", r$reason) && identical(m, md5()),
        "must-fail: a late raster whose content digest moved is refused, nothing written")
  terra::writeRaster(mk(1:5), f17, overwrite = TRUE, datatype = "INT1U")

  # No recorded digest: refused, never NA == NA.
  nod <- g; nod$landcover$co_ff04$outputs$transition_content_sha256 <- NULL
  reset(nod); invisible(Sys.setFileTime(ftr, late_t)); m <- md5()
  r <- rec(repaired = ftr)
  check(identical(r$status, "refused") && grepl("no recorded content digest", r$reason) &&
          identical(m, md5()),
        "must-fail: a late transition.tif with no recorded digest is refused")
  unlink(cfg$dir_out, recursive = TRUE)
}) else bad("terra unavailable -- fp_prov_reconcile_late() was NOT checked (a skip is not a pass)")

# --- 5h. The cached DEM reconciles against its record, and refuses a swapped file (#122) ---------
if (requireNamespace("terra", quietly = TRUE) && requireNamespace("jsonlite", quietly = TRUE)) {
  cat("\n5h. The cached DEM reconciles against its record (#122)\n")
  d <- file.path(tempdir(), paste0("fp_prov_dem_", Sys.getpid()))
  unlink(d, recursive = TRUE); dir.create(d, recursive = TRUE)
  r <- terra::rast(nrows = 4, ncols = 5, xmin = 0, xmax = 150, ymin = 0, ymax = 120, crs = "EPSG:3005")
  terra::values(r) <- seq_len(terra::ncell(r)) / 3
  f <- file.path(d, "dem_co3.tif")
  terra::writeRaster(r, f, datatype = "FLT8S", overwrite = TRUE)
  sha <- fp_raster_content_sha256(f)
  jsonlite::write_json(list(key_sha256 = "sha256:k1", dem_content_sha256 = sha),
                       file.path(d, "dem_co3.json"), auto_unbox = TRUE)
  dc <- list(status = "miss", key_sha256 = "sha256:k1", path = "dem_co3.tif")
  rc <- function(dc_, sha_ = sha, layer = "streams_co3") dem_cache_reconcile(sha_, dc_, d, layer)$verdict
  check(identical(rc(dc), "match"), "same key, same digest -> match")
  check(identical(rc(NULL), "skip"), "an entry with no run$dem_cache (pre-#122) is skipped, not failed")
  check(identical(rc(modifyList(dc, list(key_sha256 = "sha256:k0"))), "match"),
        "another key over the same cells is still a match (the key moved, the DEM did not)")
  check(identical(rc(modifyList(dc, list(path = "dem_ch3.tif"))), "mismatch"),
        "must-fail: a recorded path the network layer does not imply is a mismatch, not a skip")
  check(identical(rc(dc, layer = "streams_ch3"), "mismatch"),
        "must-fail: the same, seen from the network layer's side")
  check(identical(rc(dc, sha_ = "sha256:other"), "mismatch"),
        "must-fail: a record whose digest the same-key sidecar contradicts is a mismatch")
  r2 <- r; terra::values(r2) <- terra::values(r) + 0.5
  terra::writeRaster(r2, file.path(d, "t.tif"), datatype = "FLT8S", overwrite = TRUE)
  invisible(file.rename(file.path(d, "t.tif"), f))
  check(identical(rc(dc), "mismatch"), "must-fail: a different DEM under the recorded key is a mismatch")
  check(identical(rc(modifyList(dc, list(key_sha256 = "sha256:k0"))), "skip"),
        "a different DEM under another key is skipped (the cache was replaced)")
  invisible(file.remove(f))
  check(identical(rc(dc), "skip"), "a removed cache file is skipped (unverifiable, not contradicted)")
  unlink(d, recursive = TRUE)
} else bad("terra unavailable -- dem_cache_reconcile() was NOT checked (a skip is not a pass)")

# --- 6. Producer/guard key drift -----------------------------------------------------------------
# The guard's declared key sets are only worth their maintenance if they match what the STEPS
# actually write. A typo on either side would otherwise surface as a failure after a 30-minute
# pipeline run, and a key the producer stopped writing would surface as nothing at all.
#
# Parses the step scripts rather than grepping them. The first regex version of this reported 1 key
# where there are 9 -- loudly wrong, which was lucky; a scanner wrong in the reassuring direction
# would have reported MATCH for nothing. Hence the positive control below: the scanner must be
# shown able to FIND keys before "no mismatch" means anything.
cat("\n6. Producer/guard key drift\n")
find_calls <- function(expr, fname, acc = list()) {
  if (!is.call(expr)) return(acc)
  if (identical(as.character(expr[[1]])[1], fname)) acc[[length(acc) + 1L]] <- expr
  parts <- as.list(expr)
  for (i in seq_along(parts)) {
    # `row[1, ]` puts R EMPTY SYMBOL in the arg list. Binding it to a variable makes that
    # variable a MISSING ARGUMENT, so every later touch -- is.null(), is.call(), even the
    # tryCatch guard -- errors with "argument is missing". deparse() is the one operation that
    # handles it, returning "".
    if (!nzchar(paste(deparse(parts[[i]]), collapse = ""))) next
    if (is.call(parts[[i]])) acc <- find_calls(parts[[i]], fname, acc)
  }
  acc
}
prov_keys <- function(file, section, part = "inputs") {
  calls <- unlist(lapply(parse(file), find_calls, fname = "fp_prov_set"), recursive = FALSE)
  for (cl in calls) {
    if (!identical(as.character(cl[[3]]), section)) next
    body <- cl[[5]]                                  # the list(inputs = ..., run = ..., ...)
    target <- body[[part]]
    if (is.null(target)) return(character(0))
    # may be `list(...)`, `c(list(...), other)`, or `fp_prov_run(...)`
    lists <- c(find_calls(target, "list"), find_calls(target, "fp_prov_run"))
    nm <- unlist(lapply(lists, function(l) names(as.list(l))))
    return(sort(unique(nm[nzchar(nm)])))
  }
  character(0)
}

# Which sections actually WRITE a raster, read off the producers rather than listed by hand. A
# literal set here would match the producers by coincidence and stop covering a section added
# later -- the scope-by-coincidence shape code-check.md warns about, in the guard for the one field
# that has no other protection.
# The link_log declared set has the same shape as every other literal here: a copy of a list that
# lives in the producer, with nothing comparing the two. 01 null-fills link_log from its own literal
# `c("run_uid", "config_hash", ...)`, so a field added there and not here is simply not required, and
# one removed there leaves the guard demanding a key nothing writes. Read the producer's list.
prov_link_log_keys <- function(file) {
  calls <- unlist(lapply(parse(file), find_calls, fname = "fp_prov_null_fill"), recursive = FALSE)
  for (cl in calls) {
    keys <- unlist(lapply(find_calls(cl, "c"), function(x) as.list(x)[-1]))
    keys <- vapply(keys, function(k) if (is.character(k)) k else NA_character_, "")
    keys <- keys[!is.na(keys)]
    if (length(keys)) return(sort(unique(keys)))
  }
  character(0)
}

prov_sections_writing_toolchain <- function(section_files) {
  secs <- names(section_files)
  secs[vapply(secs, function(sec)
    "toolchain" %in% prov_keys(section_files[[sec]], sec, part = "run"), logical(1))]
}
{
  step <- function(f) file.path(dirname(sub("^--file=", "",
    grep("^--file=", commandArgs(FALSE), value = TRUE)[1])), f)
  net <- prov_keys(step("01_network_extract.R"), "network")
  fpl <- prov_keys(step("02_floodplain_model.R"), "floodplain")
  # item_ids / item_hash / item_ids_complete are supplied by fp_prov_stac_items(), spliced into
  # `inputs` at the call site, so they are not literals in the step script.
  lcv <- sort(unique(c(prov_keys(step("03_lulc_classify.R"), "landcover"),
                       c("item_ids", "item_hash", "item_ids_complete"))))
  check(length(net) > 3, "premise: the scanner resolves keys at all (positive control)")
  drift1 <- function(label, got, want) {
    d <- c(setdiff(want, got), setdiff(got, want))
    check(length(d) == 0, sprintf("%s producer writes exactly the %d declared key(s)%s",
      label, length(want),
      if (length(d)) paste0(" -- differs: ", paste(d, collapse = ", ")) else ""))
  }
  drift1("network", net, KEYS_NETWORK_INPUTS)
  drift1("network outputs", prov_keys(step("01_network_extract.R"), "network", part = "outputs"),
         KEYS_NETWORK_OUTPUTS)
  drift1("floodplain", fpl, KEYS_FLOODPLAIN)
  drift1("floodplain outputs",
         prov_keys(step("02_floodplain_model.R"), "floodplain", part = "outputs"),
         KEYS_FLOODPLAIN_OUTPUTS)
  drift1("landcover", lcv, KEYS_LANDCOVER)
  drift1("landcover outputs",
         prov_keys(step("03_lulc_classify.R"), "landcover", part = "outputs"),
         KEYS_LANDCOVER_OUTPUTS)
  # The habitat sibling (#104): the producer writes exactly the declared keys, read off 01's
  # fp_prov_set_sibling call the same way drift1 reads the fp_prov_set calls.
  f01 <- file.path(fp_root, "scripts", "floodplain_lcc", "01_network_extract.R")
  sib <- unlist(lapply(parse(f01), find_calls, fname = "fp_prov_set_sibling"), recursive = FALSE)
  sib <- Filter(function(cl) identical(cl[[5]], "habitat"), sib)
  check(length(sib) == 1L, "premise: 01 has exactly one habitat fp_prov_set_sibling call")
  if (length(sib) == 1L) {
    nm <- function(part) {
      l <- find_calls(sib[[1]][[6]][[part]], "list")
      sort(unique(unlist(lapply(l, function(x) { n <- names(as.list(x)); n[nzchar(n)] }))))
    }
    for (part in c("inputs", "outputs")) {
      want <- if (part == "inputs") KEYS_HABITAT_INPUTS else KEYS_HABITAT_OUTPUTS
      d <- c(setdiff(want, nm(part)), setdiff(nm(part), want))
      check(length(d) == 0, sprintf("habitat %s: producer writes exactly the %d declared key(s)%s",
            part, length(want), if (length(d)) paste0(" -- differs: ", paste(d, collapse = ", ")) else ""))
    }
  }

  # The `run` half. Until now this scanner read only `inputs`, which meant the toolchain block --
  # the one field #64 adds and the only one with no declared-key protection -- could be deleted from
  # both producers with every check still green. Measured: it was. The record would then quietly
  # return to the state #64 calls undiagnosable.
  # Every section fp_prov_set accepts, not just the two that write rasters today. Round 2 moved this
  # scope one level instead of removing it: the derivation was real but its CANDIDATE list was still
  # hand-written, so a network section that started writing a raster would have been invisible to
  # both this check and viol_split. fp_prov_set's own stopifnot closes the section set to these
  # three, so enumerating them is a complete candidate list rather than another coincidence.
  writers <- prov_sections_writing_toolchain(list(
    network    = step("01_network_extract.R"),
    floodplain = step("02_floodplain_model.R"),
    landcover  = step("03_lulc_classify.R")))
  # And what the block CONTAINS, not just which sections write one. Round 2 pinned the sibling
  # literal on the next line and left this one matched to its producer by coincidence -- measured,
  # renaming `gdal` to `gdal_version` in fp_toolchain(), or deleting it outright, left the whole
  # offline suite green. viol_split's "toolchain missing" arm only fires against a parsed file, i.e.
  # after a real area has already been re-run and the record written without it.
  ll <- prov_link_log_keys(step("01_network_extract.R"))
  check(length(ll) > 0, "premise: the link_log null-fill list is readable from the producer")
  check(setequal(ll, KEYS_LINK_LOG),
        sprintf("KEYS_LINK_LOG matches 01's null-fill list%s",
                if (setequal(ll, KEYS_LINK_LOG)) ""
                else paste0(" -- differs: ",
                            paste(union(setdiff(ll, KEYS_LINK_LOG),
                                        setdiff(KEYS_LINK_LOG, ll)), collapse = ", "))))
  check(setequal(names(fp_toolchain()), c(KEYS_TOOLCHAIN, KEYS_TOOLCHAIN_TERRA)),
        sprintf("KEYS_TOOLCHAIN + KEYS_TOOLCHAIN_TERRA match what fp_toolchain() returns (%s)",
                paste(names(fp_toolchain()), collapse = ", ")))
  # ... and the terra pair must come FROM terra (#117). A name check cannot see a producer that
  # fills gdal_terra from sf, which is the defect this field exists to fix wearing the new name. The
  # arm has an external reference only where the two libraries differ, so say which case this is.
  tc_now <- fp_toolchain()
  tg_now <- terra::gdal(lib = "all")
  terra_pair_is_terras <- function(tc) identical(tc$gdal_terra, as.character(tg_now$gdal[1])) &&
    identical(tc$proj_terra, as.character(tg_now$proj[1]))
  check(terra_pair_is_terras(tc_now),
        sprintf("fp_toolchain()'s gdal_terra/proj_terra are terra's (%s / %s)",
                tc_now$gdal_terra, tc_now$proj_terra))
  if (identical(tc_now$gdal, tc_now$gdal_terra) && identical(tc_now$proj, tc_now$proj_terra)) {
    cat("  info  sf and terra link the same GDAL and PROJ here, so the arm above cannot tell a\n",
        "       producer reading sf from one reading terra; it can on a machine where they differ\n")
  } else {
    ok(sprintf("premise: sf (%s / %s) and terra (%s / %s) differ here, so the arm above is discriminating",
               tc_now$gdal, tc_now$proj, tc_now$gdal_terra, tc_now$proj_terra))
    # The defect this field fixes, wearing the new names: a producer filling the pair from sf.
    check(!terra_pair_is_terras(utils::modifyList(tc_now, list(gdal_terra = tc_now$gdal,
                                                               proj_terra = tc_now$proj))),
          "must-fail: a toolchain whose gdal_terra/proj_terra are sf's IS rejected")
  }
  # The `outputs` half of the same declare-or-fail pair. SECTIONS_WITH_OUTPUTS is a JUDGEMENT about
  # which steps must publish a digest of what they produced; the derivation is what stops it drifting
  # from the producers. Neither alone: derived-only goes empty and SILENT the moment a producer drops
  # the block, which is the hole section 6 exists to close for run$toolchain.
  out_writers <- names(Filter(function(f) length(f) > 0, list(
    network    = prov_keys(step("01_network_extract.R"), "network",    part = "outputs"),
    floodplain = prov_keys(step("02_floodplain_model.R"), "floodplain", part = "outputs"),
    landcover  = prov_keys(step("03_lulc_classify.R"),   "landcover",  part = "outputs"))))
  check(setequal(out_writers, SECTIONS_WITH_OUTPUTS),
        sprintf("every producer declared to write `outputs` still does (found: %s; declared: %s)",
                if (length(out_writers)) paste(out_writers, collapse = ", ") else "NONE",
                paste(SECTIONS_WITH_OUTPUTS, collapse = ", ")))
  # And the BUILD config literal, pinned to 01's own lnk_config() calls -- the only external
  # reference the BUILD branch has. A methodology change in 01 that left the recorded config name
  # describing the old bundle goes red here.
  lit <- unique(unlist(lapply(
    unlist(lapply(parse(step("01_network_extract.R")), find_calls, fname = "lnk_config"),
           recursive = FALSE),
    function(cl) { a <- as.list(cl)[-1]; unlist(lapply(a, function(x) if (is.character(x)) x)) })))
  # 01 names the bundle once, in LNK_BUILD_CONFIG, so the parsed literals are the ASSIGNMENT and
  # nothing else. A raw "default" reappearing at a call site would show up here as a second value.
  assign_lit <- unlist(lapply(parse(step("01_network_extract.R")), function(e)
    if (is.call(e) && identical(as.character(e[[1]])[1], "<-") &&
        identical(as.character(e[[2]]), "LNK_BUILD_CONFIG")) as.character(e[[3]])))
  check(length(assign_lit) == 1L && identical(assign_lit, LNK_BUILD_CONFIG_EXPECTED),
        sprintf("01's LNK_BUILD_CONFIG is '%s', matching the guard's expectation",
                paste(assign_lit, collapse = ", ")))
  check(length(lit) == 0L,
        sprintf("no lnk_config() call site names a bundle literally (found: %s)",
                if (length(lit)) paste(lit, collapse = ", ") else "none"))

  check(setequal(writers, SECTIONS_WITH_RASTERS),
        sprintf("every raster-writing producer still records run$toolchain (found: %s)",
                if (length(writers)) paste(writers, collapse = ", ") else "NONE"))
}

# --- 7. A real area, when one is named -----------------------------------------------------------------
args <- commandArgs(trailingOnly = TRUE)
if (length(args) >= 1 && nzchar(args[1])) {
  area <- args[1]
  path <- file.path(fp_root, "data", area, "provenance.json")
  cat("\n7. Real area: ", path, "\n", sep = "")
  cat("   (repo root resolved from this script: ", fp_root, ")\n", sep = "")
  if (!file.exists(path)) {
    # Absence is reported as absence, never as a pass. Forward-only (#33) means an area not yet
    # re-run legitimately has none -- but "there was nothing to check" must not read as "clean".
    bad(sprintf("no provenance.json for area '%s' (forward-only: has it been re-run?)", area))
  } else if (file.size(path) == 0) {
    bad(sprintf("%s is 0 bytes", path))
  } else {
    prov <- jsonlite::read_json(path, simplifyVector = FALSE)
    txt <- readLines(path, warn = FALSE)
    n <- length(prov_sections(prov))
    # A loop over nothing exits 0: zero sections and "everything checked out" would otherwise be
    # indistinguishable, so zero gets its own branch.
    if (n == 0) bad("provenance.json has ZERO sections — nothing was checked") else
      ok(sprintf("%d section(s) to check", n))
    for (f in list(viol_split, viol_keys, viol_body, viol_sha_source, viol_config_name,
                   viol_schema_version, viol_coverage, viol_composition, viol_habitat)) {
      v <- f(prov); if (length(v)) for (m in v) bad(m)
    }
    # Pre-#117 raster entries: not a failure (forward-only), but say so, so a record that names only
    # sf's GDAL is never read as having named the one that warped the DEM.
    for (e in prov_sections(prov)) {
      tc <- e$body[["run"]][["toolchain"]]
      if (e$section %in% SECTIONS_WITH_RASTERS && !is.null(tc) &&
          prov_step_time(e$body) < TOOLCHAIN_TERRA_SINCE &&
          length(setdiff(KEYS_TOOLCHAIN_TERRA, names(tc))))
        cat(sprintf("  info  %s[%s] predates #117: its toolchain names sf's GDAL/PROJ only\n",
                    e$section, e$key))
    }
    v <- viol_creds(txt); if (!is.null(v)) bad(v)

    # --- 7b. INVENTORY: every entry the config says should exist, does -----------------------------
    # The properties above are all of the form "every entry PRESENT is well-formed". None of them can
    # see an entry that is simply ABSENT, so a run that died partway -- after step 2 had written its
    # sections and before step 3 wrote its own -- produces a file every one of them passes. Measured:
    # a neexdzii run that aborted in step 3 left 3 entries of an expected 5 and this script exited 0.
    #
    # That also breaks the A/B's mtime gate, which is why this is an assertion and not a nicety: step
    # 2 bumps provenance.json's mtime, so `-nt` is satisfied by a run that never reached step 3. The
    # in-band error count catches it; nothing else did.
    #
    # The expectation is DERIVED FROM THE CONFIG, not hardcoded: a literal list would silently stop
    # covering a scenario the moment one was added. Mirrors run_area.R's own resolution, including the
    # FP_SPECIES / FP_PRIMARY_SCENARIO env overrides, so a non-default-species run asserts its own set.
    cfg_dir <- file.path(fp_root, "config", area)
    if (!dir.exists(cfg_dir)) {
      bad(sprintf("no config/%s -- cannot derive the expected entry set", area))
    } else {
      ay  <- yaml::read_yaml(file.path(cfg_dir, "area.yml"))
      sp  <- Sys.getenv("FP_SPECIES", "");           if (!nzchar(sp)) sp <- ay$species
      ps  <- Sys.getenv("FP_PRIMARY_SCENARIO", "");  if (!nzchar(ps)) ps <- ay$primary_scenario
      if (is.null(ps) || !nzchar(ps)) ps <- paste0(sp, "_ff04")
      # Read it with the PRODUCER's reader. utils::read.csv and readr::read_csv disagree on a cell
      # like " TRUE" -- readr trims it to logical TRUE, read.csv's type.convert leaves a string -- so a
      # guard using the other reader derives a different expected set from the same file, and then
      # excuses the surplus as an "extra". One fact, one derivation.
      sc <- readr::read_csv(file.path(cfg_dir, "flood_scenarios.csv"), show_col_types = FALSE)
      # 02 runs run==TRUE rows OF THIS SPECIES (#23); 03 runs the primary scenario only.
      # Mirror 02_floodplain_model.R: run == TRUE rows OF THIS SPECIES (#23). which() drops NA rows
      # rather than subsetting them in as NA ids.
      sel <- sc$run == TRUE & sc$species == sp
      run_ids <- sc$scenario_id[which(sel)]
      # paste0 recycles a ZERO-LENGTH vector against its constants and returns "floodplain[]" --
      # length one, not zero. Unguarded, a config with no matching row would expect a phantom entry
      # and the failure would name the wrong cause.
      if (!length(run_ids))
        bad(sprintf("no run==TRUE '%s' rows in config/%s/flood_scenarios.csv", sp, area))
      want <- c(paste0("network[", sp, ay$min_order, "]"),
                if (length(run_ids)) paste0("floodplain[", run_ids, "]"),
                paste0("landcover[", ps, "]"))
      got  <- vapply(prov_sections(prov), function(e) paste0(e$section, "[", e$key, "]"), "")
      miss <- setdiff(want, got)
      check(length(miss) == 0,
            sprintf("all %d config-derived entries present%s", length(want),
                    if (length(miss)) paste0(" -- MISSING: ", paste(miss, collapse = ", ")) else ""))
      # Not an error, but say so: an entry nothing in the config asks for means the config moved and
      # the file still carries the old run's work.
      extra <- setdiff(got, want)
      if (length(extra)) ok(paste0("note: entries not in the current config: ",
                                   paste(extra, collapse = ", ")))
    }
    # --- 7c. RECONCILE: every published `outputs` value, re-derived from the artefact it names ----
    # THE GAP ROUND 3 MEASURED, and it is a property of the whole guard rather than of any one
    # check: every assertion above is about a KEY SET, a SHAPE or a VOCABULARY, and none reads a
    # VALUE. Measured -- all eight published `outputs` values in a real record were mutated one at a
    # time and this script printed PASS on all eight. That is exactly how `transition_patches`
    # shipped at 48 against 2032 actual patches: 42x wrong, inside `outputs_hash`, and invisible.
    # Three hand-written assertions would close three holes; this closes the class, because it
    # re-derives each value from the thing it claims to describe.
    #
    # HONEST ABOUT WHAT EACH ARM IS WORTH. The count and name arms are independent -- nothing in the
    # record produced the feature count. The DIGEST arms are semi-circular: they verify "the record
    # describes THIS file", not "this file is correct". That is still worth having, because it is
    # precisely what broke when a zero-transition run digested the previous run's raster.
    #
    # TWO VALUES MAY NOT BE RECONCILABLE and are skipped rather than faked: `dem_content_sha256`
    # when the entry predates the DEM cache or the cache has since been replaced (#122,
    # dem_cache_reconcile above), and, on a SUBSET area, `inputs.network_content_sha256` (taken
    # pre-subset, and only the post-subset layer is written). Both are reported as skipped so a
    # reader is not left thinking they were checked.
    if (requireNamespace("terra", quietly = TRUE) && requireNamespace("sf", quietly = TRUE)) {
      cat("\n7c. Reconcile — published `outputs` values against the artefacts they name\n")
      dd <- file.path(fp_root, "data", area)
      # The digest column lists are PARSED OUT OF 01, never copied. A literal here would be a second
      # copy pinned to nothing, and it is the list round 3 found incomplete.
      dig_cols <- function(nm) {
        for (e in parse(file.path(fp_root, "scripts", "floodplain_lcc", "01_network_extract.R"))) {
          f <- function(x) {
            if (!is.call(x)) return(NULL)
            if (identical(as.character(x[[1]])[1], "<-") && identical(as.character(x[[2]]), nm))
              return(as.character(as.list(x[[3]])[-1]))
            for (i in seq_along(as.list(x))) {
              pi <- as.list(x)[[i]]
              if (!nzchar(paste(deparse(pi), collapse = ""))) next
              if (is.call(pi)) { r <- f(pi); if (!is.null(r)) return(r) }
            }
            NULL
          }
          r <- f(e); if (!is.null(r)) return(r)
        }
        character(0)
      }
      KEYC <- dig_cols("NETWORK_DIGEST_KEY"); VALC <- dig_cols("NETWORK_DIGEST_VAL")
      check(length(KEYC) > 0 && length(VALC) > 0,
            sprintf("premise: the digest column lists parse out of 01 (key=%d, value=%d)",
                    length(KEYC), length(VALC)))
      eq <- function(got, want, what) check(isTRUE(all.equal(got, want)),
        sprintf("%s: recorded %s, artefact %s", what, format(got), format(want)))

      for (e in prov_sections(prov)) {
        o <- e$body[["outputs"]]; if (is.null(o)) next
        if (identical(e$section, "network")) {
          g <- file.path(dd, "aquatic_network.gpkg")
          lyr <- as.character(o[["streams_layer"]])
          if (!file.exists(g)) { bad(sprintf("network[%s]: no %s to reconcile against", e$key, basename(g)))
          } else if (!lyr %in% sf::st_layers(g)$name) {
            bad(sprintf("network[%s].outputs names layer '%s', which is not in %s",
                        e$key, lyr, basename(g)))
          } else {
            x <- sf::st_read(g, layer = lyr, quiet = TRUE)
            eq(as.integer(o[["n_segments"]]), nrow(x), sprintf("network[%s] n_segments", e$key))
            eq(as.character(o[["streams_content_sha256"]]),
               fp_table_content_sha256(x, KEYC, VALC),
               sprintf("network[%s] streams_content_sha256", e$key))
          }
          if (is.null(e$body[["inputs"]][["subset"]]))
            eq(as.character(e$body[["inputs"]][["network_content_sha256"]]),
               as.character(o[["streams_content_sha256"]]),
               sprintf("network[%s] whole-WSG area: pre- and post-subset digests agree", e$key))
          else
            ok(sprintf("network[%s] inputs.network_content_sha256 not reconcilable (pre-subset, never written)", e$key))
          # The habitat table (#104), BOTH directions: a whole-network entry without one publishes a
          # floodplain with nothing to join to, and a recorded one must describe the table on disk.
          hb <- e$body[["habitat"]]
          if (grepl(paste0("^", FP_SPECIES_WHOLE, "[0-9]+$"), e$key)) {
            if (is.null(hb)) {
              bad(sprintf("network[%s] is a whole-network entry with no habitat record (re-run step 1)", e$key))
            } else if (!file.exists(g) || !as.character(hb[["outputs"]][["layer"]]) %in% sf::st_layers(g)$name) {
              bad(sprintf("network[%s].habitat names layer '%s', which is not in %s", e$key,
                          as.character(hb[["outputs"]][["layer"]]), basename(g)))
            } else {
              ht <- sf::st_read(g, layer = as.character(hb[["outputs"]][["layer"]]), quiet = TRUE)
              eq(as.integer(hb[["outputs"]][["rows"]]), nrow(ht), sprintf("network[%s] habitat rows", e$key))
              eq(as.character(hb[["outputs"]][["table_content_sha256"]]), fp_habitat_content_sha256(ht),
                 sprintf("network[%s] habitat table_content_sha256", e$key))
            }
          }
        }
        if (identical(e$section, "floodplain")) {
          f <- file.path(dd, as.character(o[["floodplain_raster"]]))
          if (!file.exists(f)) { bad(sprintf("floodplain[%s].outputs names %s, which does not exist",
                                             e$key, basename(f)))
          } else {
            r <- terra::rast(f)
            eq(as.numeric(o[["valley_cells"]]), sum(terra::values(r) == 1, na.rm = TRUE),
               sprintf("floodplain[%s] valley_cells", e$key))
            eq(as.character(o[["floodplain_content_sha256"]]), fp_raster_content_sha256(f),
               sprintf("floodplain[%s] floodplain_content_sha256", e$key))
            # ... and the CONTAINER (#83). The digest above is deliberately container-invariant
            # (#64), so it agrees whatever metadata is bolted to the file. Nothing else looks.
            sf_bad <- fp_rast_stray_tags(f)
            check(length(sf_bad) == 0,
                  sprintf("floodplain[%s] %s carries no stray container tags%s", e$key, basename(f),
                          if (length(sf_bad)) sprintf(" (found %d: %s)", length(sf_bad),
                              paste(head(sf_bad, 3), collapse = ", ")) else ""))
          }
          rc <- dem_cache_reconcile(e$body[["inputs"]][["dem_content_sha256"]],
                                    e$body[["run"]][["dem_cache"]], dd,
                                    e$body[["inputs"]][["network_layer"]])
          if (identical(rc$verdict, "skip"))
            ok(sprintf("floodplain[%s] dem_content_sha256 not reconcilable: %s", e$key, rc$why))
          else check(identical(rc$verdict, "match"),
                     sprintf("floodplain[%s] dem_content_sha256 matches the cached DEM (%s)", e$key, rc$why))
        }
        if (identical(e$section, "landcover")) {
          np <- as.integer(o[["transition_patches"]])
          tr <- o[["transition_raster"]]
          # The NA/name pair must agree with the patch count in BOTH directions -- a named file on a
          # zero-patch run and an NA on a populated one are different defects.
          if (is.na(np) || np == 0L) {
            check(is.null(tr) || is.na(tr),
                  sprintf("landcover[%s] zero patches -> transition_raster is null, not a filename", e$key))
          } else {
            f <- file.path(dd, "rasters", e$key, as.character(tr))
            if (!file.exists(f)) bad(sprintf("landcover[%s].outputs names %s, which does not exist",
                                             e$key, f))
            else eq(as.character(o[["transition_content_sha256"]]), fp_raster_content_sha256(f),
                    sprintf("landcover[%s] transition_content_sha256", e$key))
            span <- unlist(e$body[["inputs"]][["change_interval"]])
            g <- file.path(dd, "floodplain_landcover.gpkg")
            lyr <- paste0("transition_", e$key, "_", span[1], "_", span[2])
            if (!file.exists(g) || !lyr %in% sf::st_layers(g)$name)
              bad(sprintf("landcover[%s]: no layer %s to reconcile transition_patches against",
                          e$key, lyr))
            else eq(np, nrow(sf::st_read(g, layer = lyr, quiet = TRUE)),
                    sprintf("landcover[%s] transition_patches", e$key))
          }
          # The CLASSIFIED years, reconciled against the ARTEFACTS (#79). Every other check on this
          # field is internal: viol_coverage asserts the digest year set equals inputs$years, and
          # both come from the same run, so they cannot disagree. Nothing read rasters/<scen>/ or
          # the gpkg layer list. So an area reverted from lulc_annual back to three years records
          # three years, passes green, and keeps four orphan classified_* layers and four orphan
          # .tifs describing years the record says were never modelled -- #55's orphan class, which
          # gpkg_prune-legacy.R's transition-only pattern does not sweep. This is the detector the
          # one-way door needs; without it the hazard is enforced by a comment.
          yrs_rec <- sort(as.integer(unlist(e$body[["inputs"]][["years"]])))
          rd      <- file.path(dd, "rasters", e$key)
          tifs    <- sort(as.integer(sub("^classified_([0-9]{4})\\.tif$", "\\1",
                     grep("^classified_[0-9]{4}\\.tif$", list.files(rd), value = TRUE))))
          if (!length(tifs)) {
            bad(sprintf("landcover[%s]: no classified_<yr>.tif under %s to reconcile years against",
                        e$key, rd))
          } else {
            check(identical(tifs, yrs_rec),
                  sprintf("landcover[%s] classified tif years reconcile (disk {%s} vs recorded {%s})",
                          e$key, paste(tifs, collapse = ","), paste(yrs_rec, collapse = ",")))
          }
          # No raster newer than the run stamp that describes it (#126) -- the publish layer's
          # staging rule, checked here so an in-place edit that forgot to re-stamp fails in this
          # repo rather than at stac_floodplains_bc's 01_stage.R.
          late <- tryCatch(fp_prov_late_rasters(dd, e$key, e$body),
                           error = function(err) paste("ERROR:", conditionMessage(err)))
          check(!length(late),
                sprintf("landcover[%s]: no raster newer than run$datetime_utc %s%s", e$key,
                        e$body[["run"]][["datetime_utc"]] %||% "(absent)",
                        if (length(late)) paste0(" -- LATE: ", paste(basename(late), collapse = ", "),
                                                 " (re-stamp: raster_strip-tags.R ", area, ")") else ""))
          # The PER-YEAR classified digests, reconciled against the rasters they name (#83). Until
          # now `classified_content_sha256` was the one recorded digest never re-derived from its
          # artefact: viol_coverage asserts its year set equals inputs$years, and both come from
          # the same run, so they cannot disagree. That makes it the field an in-place raster edit
          # could move with nothing to notice -- which is exactly what raster_strip-tags.R does.
          # It is also the assertion that proves the repair changed only the container.
          #
          # The CONTAINER is checked in the same loop, and separately, because the digest cannot
          # see it: fp_raster_content_sha256() is container-invariant by design (#64), so a raster
          # carrying 30 gdalcubes tags digests identically to a clean one.
          csha <- e$body[["inputs"]][["classified_content_sha256"]]
          if (!length(csha)) {
            bad(sprintf("landcover[%s]: inputs$classified_content_sha256 is empty", e$key))
          } else {
            # ITERATE AND COUNT THE SAME THING. `for (yr in names(csha))` over a length>0 object
            # with no names -- a JSON array rather than an object -- runs zero times, and reporting
            # length(csha) then prints "all 7 re-derive" having read nothing. Assert the shape, then
            # report the number actually visited.
            check(length(names(csha)) == length(csha),
                  sprintf("landcover[%s] classified_content_sha256 is keyed by year (%d of %d named)",
                          e$key, length(names(csha)), length(csha)))
            n_seen <- 0L; n_bad_sha <- 0L; n_bad_tag <- 0L; tag_eg <- character(0)
            for (yr in names(csha)) {
              n_seen <- n_seen + 1L
              cf <- file.path(rd, paste0("classified_", yr, ".tif"))
              if (!file.exists(cf)) { n_bad_sha <- n_bad_sha + 1L; next }
              if (!identical(as.character(csha[[yr]]), fp_raster_content_sha256(cf)))
                n_bad_sha <- n_bad_sha + 1L
              tg <- fp_rast_stray_tags(cf)
              if (length(tg)) { n_bad_tag <- n_bad_tag + 1L
                                if (!length(tag_eg)) tag_eg <- head(tg, 3) }
            }
            check(n_bad_sha == 0L && n_seen == length(csha),
                  sprintf("landcover[%s] all %d classified_content_sha256 re-derive from their .tif%s",
                          e$key, n_seen,
                          if (n_bad_sha) sprintf(" (%d MISMATCH)", n_bad_sha) else ""))
            check(n_bad_tag == 0L,
                  sprintf("landcover[%s] no classified_*.tif carries stray container tags%s",
                          e$key,
                          if (n_bad_tag) sprintf(" (%d of %d dirty, e.g. %s)", n_bad_tag,
                              n_seen, paste(tag_eg, collapse = ", ")) else ""))
          }
          if (!is.na(np) && np > 0L) {
            tf <- file.path(rd, as.character(tr))
            if (file.exists(tf)) {
              tt <- fp_rast_stray_tags(tf)
              check(length(tt) == 0,
                    sprintf("landcover[%s] transition.tif carries no stray container tags%s", e$key,
                            if (length(tt)) sprintf(" (found %d)", length(tt)) else ""))
            }
          }

          # The composition table (#108), BOTH directions: a table with no record is an output nobody
          # vouches for; a record with no table describes a file that does not exist. Then the
          # recorded digest and row count, re-derived from the table.
          gl <- file.path(dd, "floodplain_landcover.gpkg")
          if (file.exists(gl)) {
            span <- unlist(e$body[["inputs"]][["change_interval"]])
            clyr <- paste0("composition_", e$key, "_", span[1], "_", span[2])
            all_c <- grep(paste0("^composition_", e$key, "_"), sf::st_layers(gl)$name, value = TRUE)
            has_t <- clyr %in% all_c
            cp <- e$body[["composition"]]
            # Any OTHER span's table for this scenario is an orphan: its record was replaced.
            for (o in setdiff(all_c, clyr))
              bad(sprintf("landcover[%s]: %s is an orphan -- the record describes %s", e$key, o, clyr))
            if (has_t && is.null(cp)) {
              bad(sprintf("landcover[%s]: %s exists with no composition record", e$key, clyr))
            } else if (!has_t && !is.null(cp)) {
              bad(sprintf("landcover[%s].composition names %s, which is not in the gpkg", e$key, clyr))
            } else if (has_t) {
              if (!exists("fp_composition_digest"))
                source(file.path(fp_root, "scripts", "floodplain_lcc", "fp_composition.R"))
              ct <- sf::st_read(gl, layer = clyr, quiet = TRUE)
              eq(as.integer(cp[["outputs"]][["rows"]]), nrow(ct), sprintf("landcover[%s] composition rows", e$key))
              eq(as.character(cp[["outputs"]][["table_content_sha256"]]), fp_composition_digest(ct),
                 sprintf("landcover[%s] composition table_content_sha256", e$key))
            } else if (!file.exists(file.path(dd, paste0("lulc_summary_", e$key, ".rds")))) {
              # Step 3 unlinks this marker when it writes the landcover record and rewrites it only
              # AFTER the composition, so record-present + marker-absent + no table is a step 3 that
              # died in its composition -- not an area predating #108, which still has its marker.
              bad(sprintf("landcover[%s] has no composition and no lulc_summary_%s.rds: step 3 died in its composition (re-run step 3, or composition_build.R)",
                          e$key, e$key))
            } else {
              ok(sprintf("landcover[%s] has no composition table yet (forward-only, #108)", e$key))
            }
          }
          if (!file.exists(gl)) {
            bad(sprintf("landcover[%s]: no floodplain_landcover.gpkg to reconcile layer years", e$key))
          } else {
            pre  <- paste0("classified_", e$key, "_")
            lyrs <- sort(as.integer(sub(pre, "",
                    grep(paste0("^", pre, "[0-9]{4}$"), sf::st_layers(gl)$name, value = TRUE))))
            check(identical(lyrs, yrs_rec),
                  sprintf("landcover[%s] classified gpkg layer years reconcile (gpkg {%s} vs recorded {%s})",
                          e$key, paste(lyrs, collapse = ","), paste(yrs_rec, collapse = ",")))
          }
        }
      }
    } else {
      bad("terra/sf unavailable -- `outputs` values were NOT reconciled (a skip is not a pass)")
    }

    if (n > 0) check(TRUE, "real file checked against all properties")
  }
}

cat("\n", if (FAILS == 0L) "PASS — all properties hold, and each was shown able to fail.\n"
         else sprintf("FAIL — %d problem(s).\n", FAILS), sep = "")
quit(status = if (FAILS == 0L) 0L else 1L)
