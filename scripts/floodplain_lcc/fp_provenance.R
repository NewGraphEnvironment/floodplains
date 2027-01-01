#!/usr/bin/env Rscript
#
# fp_provenance.R  —  the per-area run-provenance record (#33)
#
# Writes data/<area>/provenance.json: one machine-readable block per area recording WHAT PRODUCED
# the floodplain products. Without it, a published `gross_loss_ha` cannot be traced to the link
# config, the package versions, or -- the sharp edge -- the landcover raster it came from.
# `io-lulc-annual-v02` is a REMOTE Planetary Computer collection that can be reprocessed upstream,
# and drift caches by request hash, so a stale local cache keeps serving the old raster while a
# fresh machine silently gets the new one. Consumed by stac_floodplains_bc (#17) as STAC item
# properties; the coupling stays one-way (that repo PULLS, this one never calls it).
#
# SHAPE -- one file, three sections, each written by the step that knows the facts:
#
#   { "area", "wsg", "schema_version",
#     "network":    { "<sp><order>": { inputs, inputs_hash, outputs, outputs_hash,
#                                      link_log, link_log_note, run } },
#     "floodplain": { "<scenario>":  { inputs, inputs_hash, outputs, outputs_hash, run } },
#     "landcover":  { "<scenario>":  { inputs, inputs_hash, outputs, outputs_hash, run } } }
#
# Steps run INDEPENDENTLY (`run_area.R morr 3` is normal) and key differently -- step 1 by
# species+order, steps 2/3 by scenario. So each step read-modify-writes only its own section; a
# single writer at the end of run_area.R would have to blank or fabricate the steps that did not
# run.
#
# inputs vs run is the load-bearing split, inherited from #52: `inputs` is a function of the
# INPUTS and must be byte-stable across reruns; `run` is the run EVENT and is free to vary. It is
# what makes the acceptance criterion ("re-running with an unchanged config reproduces the same
# values") checkable at all -- a whole-file comparison could never pass with a timestamp in it.
# provenance-check.R enforces the split, so it is a control and not a convention.
#
# `outputs` is the THIRD half, added by #65, and it is not a filing convenience either. Before it,
# two of the three sections hashed a DESCRIPTION OF THE JOB and called it evidence about the
# result: the network's hashed set contained nothing derived from the network's content, and the
# floodplain's was entirely VCA parameters plus the DEM's grid -- so NRCan re-deriving MRDEM at the
# same resolution moved not one character. Two questions need two hashes:
#
#   did the INGREDIENTS change?  -> a digest of the input DATA, inside `inputs`  -> inputs_hash
#   did the ANSWER change?       -> a digest of what we PRODUCED, in `outputs`   -> outputs_hash
#
# You want both, because "same answer from different data" is worth knowing (the change fell
# outside our AOI, or we got lucky) and "different answer" is worth knowing louder. One hash cannot
# tell you which happened, which is why `outputs` is never folded into `inputs_hash`.

`%||%` <- function(a, b) if (is.null(a)) b else a

# 2 (#65): every section may now carry an `outputs` sibling with its own `outputs_hash`, and
# `sha_source` became a closed vocabulary. Bumping this is only half of a schema change -- see
# provenance-check.R, which asserts the version and the field set TOGETHER. `fp_prov_read` stamps
# the current version on every read, so a bump plus a partial re-run would otherwise label v1
# sections v2 and `stac_floodplains_bc` is downstream of that label.
FP_PROV_SCHEMA_VERSION <- 2L

# Which sections publish an `outputs` block (#65), declared HERE rather than in a guard because
# both the guard and provenance_ab-compare.R need it and a second copy would drift. It is a
# JUDGEMENT -- "this step must publish a digest of what it produced" is not a fact readable from
# the producers -- so provenance-check.R section 6 pairs it with a derivation from the step scripts
# and asserts the two setequal. Derived alone would go empty and SILENT the moment a producer
# dropped the block; declared alone would drift from the code.
FP_SECTIONS_WITH_OUTPUTS <- c("network", "floodplain", "landcover")

fp_prov_path <- function(cfg) file.path(cfg$dir_out, "provenance.json")

# --- Read ------------------------------------------------------------------------------------
# Returns an empty skeleton when absent. Guards on NON-EMPTY, not existence: `cmd > file`
# truncates before the command runs, so a crashed writer can leave a 0-byte file that an
# existence check would bless forever. A corrupt file is reported, never silently discarded --
# losing a prior species' section to a parse error is exactly the damage #23 was about.
fp_prov_read <- function(cfg) {
  path <- fp_prov_path(cfg)
  empty <- list(area = cfg$area, wsg = cfg$watershed_group,
                schema_version = FP_PROV_SCHEMA_VERSION,
                network = list(), floodplain = list(), landcover = list())
  if (!file.exists(path) || file.size(path) == 0) return(empty)
  got <- tryCatch(
    jsonlite::read_json(path, simplifyVector = FALSE),
    error = function(e) {
      stop("provenance.json at ", path, " is unreadable (", conditionMessage(e), "). ",
           "Move it aside and re-run; do NOT delete it blind -- it may hold another ",
           "species' sections.", call. = FALSE)
    })
  for (s in c("network", "floodplain", "landcover")) got[[s]] <- got[[s]] %||% list()
  got$area <- cfg$area
  got$wsg <- cfg$watershed_group
  got$schema_version <- FP_PROV_SCHEMA_VERSION
  got
}

# --- Write -----------------------------------------------------------------------------------
# ATOMIC: serialize to a tempfile in the SAME directory (so the rename cannot cross a filesystem
# and silently degrade to a copy), then rename over the target. A failed or killed run then
# leaves the previous good file rather than a half-written one.
#
# Keys are sorted at every level so two runs with identical content serialize to identical bytes.
# jsonlite preserves insertion order, and R's list assignment appends -- so without this, adding a
# second species would reorder nothing but a re-run under a different code path could, and the
# determinism check would fail for a reason that is not a content change.
fp_prov_write <- function(cfg, prov) {
  path <- fp_prov_path(cfg)
  fp_prov_assert_unique(prov, "provenance")
  fp_prov_assert_serializable(prov, "provenance")
  txt <- jsonlite::toJSON(fp_prov_sort(prov), auto_unbox = TRUE, pretty = TRUE,
                          null = "null", na = "null", digits = NA)
  tmp <- tempfile("provenance", tmpdir = dirname(path), fileext = ".json")
  on.exit(unlink(tmp), add = TRUE)
  writeLines(txt, tmp)
  if (!file.rename(tmp, path)) {
    stop("failed to write ", path, call. = FALSE)   # file.rename returns FALSE, it does not error
  }
  invisible(path)
}

# A duplicate key is silent damage: `c(list(a = 1), list(a = 2))` gives a two-element list that
# serializes to a JSON object with the key twice, and `x$a` then returns whichever came first --
# so a later assignment appears to take and does not. Caught by this guard's own fixture while
# writing it, where it surfaced twice as unrelated-looking failures three checks apart. Refuse it
# at the boundary rather than hunt the symptoms.
fp_prov_assert_unique <- function(x, path) {
  if (!is.list(x)) return(invisible(NULL))
  nm <- names(x)
  if (!is.null(nm) && any(nzchar(nm))) {
    dup <- unique(nm[duplicated(nm)])
    if (length(dup)) {
      stop("provenance: duplicate key(s) at ", path, ": ", paste(dup, collapse = ", "),
           call. = FALSE)
    }
    for (k in nm) fp_prov_assert_unique(x[[k]], paste0(path, "$", k))
  } else {
    for (i in seq_along(x)) fp_prov_assert_unique(x[[i]], sprintf("%s[[%d]]", path, i))
  }
  invisible(NULL)
}

# jsonlite reports an unserializable value as "No method asJSON S3 class: <class>" with no path,
# which for a nested document is a scavenger hunt. Name the key instead. Cheap, and it is how the
# pq__text failure above would have announced itself in one line rather than three probes.
fp_prov_assert_serializable <- function(x, path) {
  if (is.null(x)) return(invisible(NULL))
  if (is.list(x)) {
    nm <- names(x)
    for (i in seq_along(x)) {
      fp_prov_assert_serializable(x[[i]], if (!is.null(nm) && nzchar(nm[i]))
                                            paste0(path, "$", nm[i]) else sprintf("%s[[%d]]", path, i))
    }
    return(invisible(NULL))
  }
  ok <- is.atomic(x) || inherits(x, "AsIs")
  if (!ok) {
    stop("provenance: value at ", path, " has class <", paste(class(x), collapse = "/"),
         "> which jsonlite cannot serialize. Coerce it in fp_prov_scalar().", call. = FALSE)
  }
  invisible(NULL)
}

# Recursively sort named lists by name. Unnamed lists (JSON arrays -- the item-id vectors) keep
# their order, because that order is data.
fp_prov_sort <- function(x) {
  if (!is.list(x)) return(x)
  x <- lapply(x, fp_prov_sort)
  nm <- names(x)
  if (is.null(nm) || any(!nzchar(nm))) return(x)
  x[order(nm)]
}

# --- Set one section entry -------------------------------------------------------------------
# The whole read-modify-write. Sequential by construction: run_area.R is one process per area, and
# run_region.R runs groups in series as subprocesses, so two writers never race. A second species
# lands ALONGSIDE the first (#23) rather than replacing the file.
fp_prov_set <- function(cfg, section, key, value) {
  stopifnot(section %in% c("network", "floodplain", "landcover"),
            is.character(key), length(key) == 1L, nzchar(key))
  # The write below is a WHOLE-ENTRY replace, so a caller passing only `outputs` -- the natural
  # shape once #72 adds a vector digest from a second producer -- would blank `inputs` and set
  # `inputs_hash` to NA via fp_prov_hash(NULL). Refuse it here rather than discover it in a
  # published record.
  # `[[`, NEVER `$`. Measured: `$` PARTIAL-MATCHES, so `value$inputs` on an entry carrying
  # `inputs_hash` and no `inputs` returns the HASH -- and this guard, written to refuse exactly that
  # entry, waves it through. The same trap is pinned with a premise assertion in provenance-check.R.
  if (is.null(value[["inputs"]])) {
    stop("provenance: ", section, "[", key, "] was written with no `inputs` block. fp_prov_set ",
         "REPLACES the whole entry, so an outputs-only write would blank the inputs half.",
         call. = FALSE)
  }
  path <- fp_prov_path(cfg)
  before <- if (file.exists(path)) file.mtime(path) else NA
  prov <- fp_prov_read(cfg)

  # One scalar per section over the STABLE half. It is what makes #33's second acceptance
  # criterion -- "changing the config, bumping a package, or the landcover being reprocessed each
  # produce a VISIBLY different block" -- a one-line assertion rather than a JSON diff, and it is
  # the value stac#17 should publish. Computed here, once, so the three producers cannot disagree
  # about how it is derived.
  value$inputs_hash <- fp_prov_hash(value[["inputs"]])
  # `outputs` (#65) is the SECOND question, and it needs its own scalar because one hash cannot
  # answer both. "Same ingredients?" is `inputs_hash`; "same answer?" is `outputs_hash`. Folding a
  # digest of what we produced into `inputs_hash` would muddle the single clean question that hash
  # exists to answer -- and "same answer from different data" is worth knowing (the change fell
  # outside our AOI) separately from "different answer", which is worth knowing louder.
  #
  # Assigned ONLY when `outputs` is present, deliberately. fp_prov_hash(NULL) returns NA_character_,
  # so an unconditional assignment would stamp every entry with a null `outputs_hash` -- and a guard
  # asserting "this section has no outputs_hash" could then never fire. An absent key has to stay
  # absent for absence to mean anything.
  if (!is.null(value[["outputs"]])) value$outputs_hash <- fp_prov_hash(value[["outputs"]])
  prov[[section]][[key]] <- value

  # Lost-update detection. Two `FP_SPECIES=... run_area.R <area>` processes against one data dir
  # would both read the old file and both write it, and the second would silently drop the first's
  # section. The window is small (read and write are adjacent) but the failure is silent, which is
  # the kind this repo has been bitten by. Turn it into a loud one.
  if (!is.na(before) && file.exists(path) && !identical(file.mtime(path), before)) {
    stop("provenance: ", basename(path), " changed while this run was writing it -- another ",
         "process is writing the same area. Run areas/species SEQUENTIALLY.", call. = FALSE)
  }
  fp_prov_write(cfg, prov)
  message("Provenance: ", section, "[", key, "] -> ", basename(fp_prov_path(cfg)))
  invisible(prov)
}

# --- Set one SIBLING block inside an existing entry (#108) --------------------------------------
# A product computed AFTER a step's own record -- the composition table, which step 3 and the
# standalone composition_build.R both derive from the rasters step 3 wrote -- is recorded beside that
# entry's `inputs`, the way `link_log` sits beside the network's. Never as a new top-level section:
# stac_floodplains_bc's reader refuses an unrecognised top-level key (by design, so a renamed section
# cannot read as a step that did not run), and a fourth section would stop it publishing every area
# that gained one. It reads explicit paths below that level, so a sibling is inert there.
#
# The entry's own `inputs_hash` / `outputs_hash` are NOT recomputed: they describe the step's run,
# and re-deriving them from a JSON round trip of that run would be a second derivation of a fact
# already recorded. The sibling gets its own pair. Declared per section so provenance-check.R can
# whitelist it rather than meet it as an undeclared body key.
#
# `habitat` (#104) is the whole-network area's habitat table, written by step 1 in whole mode beside the
# network it is keyed to. Its own record because it is a different read (link's habitat tables, not
# streams) and only whole-network areas carry it.
FP_PROV_SIBLINGS <- list(network = "habitat", landcover = "composition")

fp_prov_set_sibling <- function(cfg, section, key, sibling, value) {
  stopifnot(section %in% names(FP_PROV_SIBLINGS), sibling %in% FP_PROV_SIBLINGS[[section]],
            is.character(key), length(key) == 1L, nzchar(key))
  if (is.null(value[["inputs"]])) stop("provenance: ", section, "[", key, "].", sibling,
                                       " was written with no `inputs` block.", call. = FALSE)
  path <- fp_prov_path(cfg)
  before <- if (file.exists(path)) file.mtime(path) else NA
  prov <- fp_prov_read(cfg)
  if (is.null(prov[[section]][[key]])) {
    stop("provenance: no ", section, "[", key, "] entry to attach `", sibling, "` to -- the step ",
         "that produces it has not run (or not since #33) for this area.", call. = FALSE)
  }
  value$inputs_hash <- fp_prov_hash(value[["inputs"]])
  if (!is.null(value[["outputs"]])) value$outputs_hash <- fp_prov_hash(value[["outputs"]])
  prov[[section]][[key]][[sibling]] <- value
  if (!is.na(before) && file.exists(path) && !identical(file.mtime(path), before)) {
    stop("provenance: ", basename(path), " changed while this run was writing it -- another ",
         "process is writing the same area. Run areas/species SEQUENTIALLY.", call. = FALSE)
  }
  fp_prov_write(cfg, prov)
  message("Provenance: ", section, "[", key, "].", sibling, " -> ", basename(path))
  invisible(prov)
}

# --- An IN-PLACE repair moves the run stamp (#126) ----------------------------------------------
# `landcover[<scen>].run.datetime_utc` is when the rasters it describes came to be. A repair that
# rewrites them in place (raster_strip-tags.R, #83) makes new bytes, so the stamp has to move with
# them: stac_floodplains_bc publishes it as `nge:produced_datetime`, and its freshness guard
# (`fp_prov_rasters_current`) refuses to stage a raster newer than it. PR #85 left the stamp behind,
# and necr and kotl became unpublishable while reporting a production time three hours early.
#
# The rasters that guard compares, and the rule it compares them by, mirrored here so a record this
# repo writes cannot be one that the publish layer refuses: every classified_<yyyy>.tif under
# rasters/<scen>/ plus transition.tif, each mtime FLOORED to the second (the stamp is written to the
# second, so a raster from the record's own second is the record's own raster).
FP_PROV_TS_FMT <- "%Y-%m-%dT%H:%M:%SZ"

fp_prov_lc_rasters <- function(dir_out, key) {
  rd <- file.path(dir_out, "rasters", key)
  tr <- file.path(rd, "transition.tif")
  c(sort(list.files(rd, pattern = "^classified_[0-9]{4}\\.tif$", full.names = TRUE)),
    tr[file.exists(tr)])
}

fp_prov_ts <- function(x) {
  if (!is.character(x) || length(x) != 1L) return(as.POSIXct(NA))
  as.POSIXct(x, format = FP_PROV_TS_FMT, tz = "UTC")
}

# The rasters of landcover[<key>] written AFTER the run stamp that describes them. An unparseable
# stamp is an error, not an empty answer: "nothing is late" from a stamp that could not be read is
# the guard failing toward pass.
fp_prov_late_rasters <- function(dir_out, key, entry) {
  stamp <- entry[["run"]][["datetime_utc"]]
  rec <- fp_prov_ts(stamp)
  if (is.na(rec)) stop("provenance: landcover[", key, "] has no parseable run$datetime_utc (",
                       if (is.null(stamp)) "absent" else deparse(stamp)[1], ")", call. = FALSE)
  p <- fp_prov_lc_rasters(dir_out, key)
  p[floor(as.numeric(file.mtime(p))) > as.numeric(rec)]
}

# Move landcover[<key>].run.datetime_utc to `datetime_utc` and append `repair` to run$repairs, with
# the stamp it replaced, so the original step-3 time is kept and run$toolchain (which describes the
# step-3 run, not the repair) is not left silently describing bytes another terra rewrote.
#
# ONLY `run` moves. Deliberately not routed through fp_prov_set(): that recomputes inputs_hash from
# a JSON round trip of the recorded `inputs`, and the round trip MOVES it -- read_json() returns an
# `I(c(2017L, 2023L))` vector as a list, which fp_prov_hash() serializes as `[[2017],[2023]]`
# (measured on every live landcover entry, #126 plan review). fp_prov_set_sibling() avoids it the
# same way: edit in place, write through fp_prov_write().
#
# VERIFIED ON DISK, NOT IN MEMORY. Comparing the edited object with the one it was edited from only
# tests the three assignment lines above it. The check that can disagree is the FILE: parsed raw
# (read_json, not fp_prov_read, which overwrites area/wsg/schema_version from cfg and so would hide
# a cfg that disagrees with the file) before and after the write, with this entry's run removed,
# compared with identical() -- not fp_prov_hash(), which serializes 2017L and 2017 alike. On any
# difference the original bytes are written back before stopping.
fp_prov_restamp <- function(cfg, key, datetime_utc, repair) {
  stopifnot(is.character(key), length(key) == 1L, nzchar(key), is.list(repair),
            length(repair) > 0L, !is.null(names(repair)), all(nzchar(names(repair))))
  new_t <- fp_prov_ts(datetime_utc)
  if (is.na(new_t)) stop("provenance: re-stamp value ", deparse(datetime_utc)[1], " is not ",
                         FP_PROV_TS_FMT, call. = FALSE)
  path <- fp_prov_path(cfg)
  if (!file.exists(path) || file.size(path) == 0)
    stop("provenance: no ", path, " to re-stamp", call. = FALSE)
  before <- file.mtime(path)
  orig_bytes <- readBin(path, "raw", file.size(path))
  raw_before <- jsonlite::read_json(path, simplifyVector = FALSE)
  prov <- fp_prov_read(cfg)
  ent <- prov[["landcover"]][[key]]
  if (is.null(ent)) stop("provenance: no landcover[", key, "] entry to re-stamp", call. = FALSE)
  old <- ent[["run"]][["datetime_utc"]]
  old_t <- fp_prov_ts(old)
  if (is.na(old_t)) stop("provenance: landcover[", key, "] has no parseable run$datetime_utc to ",
                         "re-stamp from", call. = FALSE)
  # A stamp only moves forward. An earlier one would claim the bytes predate the run that wrote them.
  if (new_t <= old_t) stop("provenance: refusing to re-stamp landcover[", key, "] from ", old,
                           " to ", datetime_utc, " -- not later than the current stamp", call. = FALSE)
  # The stamp is also the ONLY evidence of which floodplain the rasters were masked to:
  # fp_composition.R refuses when floodplain[].run is later than landcover[].run, and the landcover
  # record holds no floodplain digest. Re-stamping past a step-2 re-run would switch that guard off
  # and let a composition be built from rasters masked to the old floodplain (code-check round 2).
  # So the floodplain is compared with the STEP-3 time -- the first repair's previous stamp once
  # there has been one -- never with a stamp an earlier repair already moved.
  reps <- ent[["run"]][["repairs"]]
  step3 <- if (length(reps)) reps[[1]][["previous_datetime_utc"]] else old
  step3_t <- fp_prov_ts(step3 %||% NA_character_)
  if (is.na(step3_t)) stop("provenance: landcover[", key, "].run.repairs[[1]] has no parseable ",
                           "previous_datetime_utc, so the step-3 time is unknown", call. = FALSE)
  fp_ent <- prov[["floodplain"]][[key]]
  fp_t <- fp_prov_ts(fp_ent[["run"]][["datetime_utc"]] %||% NA_character_)
  # No floodplain entry: nothing to order against. An entry whose stamp cannot be read is NOT that
  # -- `NA > x` would wave the re-stamp through (the isTRUE() form fp_composition.R uses).
  if (!is.null(fp_ent) && is.na(fp_t))
    stop("provenance: floodplain[", key, "] has no parseable run$datetime_utc, so it cannot be ",
         "ordered against the landcover step", call. = FALSE)
  if (!is.na(fp_t) && fp_t > step3_t)
    stop("provenance: refusing to re-stamp landcover[", key, "]: floodplain[", key, "] was re-run (",
         prov[["floodplain"]][[key]][["run"]][["datetime_utc"]], ") after the landcover step (",
         step3, "), so these rasters are masked to the OLD floodplain. Re-run step 3.", call. = FALSE)

  repair$previous_datetime_utc <- old
  repair$datetime_utc <- datetime_utc
  upd <- prov
  upd[["landcover"]][[key]][["run"]][["datetime_utc"]] <- datetime_utc
  upd[["landcover"]][[key]][["run"]][["repairs"]] <-
    c(ent[["run"]][["repairs"]] %||% list(), list(repair))

  if (!identical(file.mtime(path), before)) {
    stop("provenance: ", basename(path), " changed while this run was writing it -- another ",
         "process is writing the same area. Run areas/species SEQUENTIALLY.", call. = FALSE)
  }
  fp_prov_write(cfg, upd)

  sans_run <- function(p) { p[["landcover"]][[key]][["run"]] <- NULL; fp_prov_sort(p) }
  raw_after <- jsonlite::read_json(path, simplifyVector = FALSE)
  if (!identical(sans_run(raw_before), sans_run(raw_after)) ||
      !identical(raw_after[["landcover"]][[key]][["run"]][["datetime_utc"]], datetime_utc)) {
    writeBin(orig_bytes, path)
    stop("provenance: re-stamping landcover[", key, "] changed more than its run block on disk; ",
         "the original ", basename(path), " has been restored", call. = FALSE)
  }
  message("Provenance: landcover[", key, "].run.datetime_utc ", old, " -> ", datetime_utc,
          " (", repair[["kind"]] %||% "repair", ")")
  invisible(upd)
}

# --- An in-place repair of a landcover entry's OUTPUTS (#53) -----------------------------------
# The group-line backfill (gpkg_backfill-split.R) re-vectorises transition.tif unclipped, so the
# transition layer gains its outside pieces and `outputs.transition_patches` -- which
# provenance-check.R 7c reconciles against the layer's rows -- has to move with it. Nothing else
# does: the rasters, their digests and every `inputs` field are the step-3 run's, untouched.
#
# The fp_prov_restamp() shape, for the same reason: fp_prov_set() recomputes inputs_hash from a JSON
# round trip, which MOVES it (#126). Only `outputs`, `outputs_hash` and `run.repairs` change, the
# file is compared on disk before and after with everything else, and the original bytes come back
# on any other difference. `run.datetime_utc` does NOT move -- it is when the rasters were written
# (#126), and these are not rewritten -- so the repair's previous_datetime_utc equals it, and
# repairs[[1]].previous_datetime_utc stays the step-3 time.
#
# The new outputs_hash is fp_prov_hash() over the round-tripped outputs, so the recorded hash must
# first re-derive from the round-tripped CURRENT outputs: if it does not, this record's outputs do
# not survive the round trip and a recomputed hash would move for that reason alone. Refused.
#
# `update` names fields of `outputs` to change; a field outputs does not have is refused (this is a
# repair of a count, not a schema change). An update that changes nothing writes nothing.
# The refusals fp_prov_set_outputs() makes about the RECORD, as their own read-only check, so a caller
# that writes layers first (gpkg_backfill-split.R) can run them before its first write rather than
# discover them after, with the gpkg split and the record still describing the clipped layer.
fp_prov_outputs_premise <- function(cfg, key, fields) {
  ent <- fp_prov_read(cfg)[["landcover"]][[key]]
  if (is.null(ent) || is.null(ent[["outputs"]]))
    stop("provenance: no landcover[", key, "] outputs to repair", call. = FALSE)
  unknown <- setdiff(fields, names(ent[["outputs"]]))
  if (length(unknown))
    stop("provenance: landcover[", key, "].outputs has no ", paste(unknown, collapse = ", "),
         " -- this repairs recorded fields, it does not add them", call. = FALSE)
  if (!identical(fp_prov_hash(ent[["outputs"]]), ent[["outputs_hash"]]))
    stop("provenance: landcover[", key, "].outputs_hash does not re-derive from its round-tripped ",
         "outputs, so a recomputed hash would move for that reason alone. Re-run step 3.", call. = FALSE)
  if (is.na(fp_prov_ts(ent[["run"]][["datetime_utc"]] %||% NA_character_)))
    stop("provenance: landcover[", key, "] has no parseable run$datetime_utc", call. = FALSE)
  invisible(ent)
}

fp_prov_set_outputs <- function(cfg, key, update, repair) {
  stopifnot(is.character(key), length(key) == 1L, nzchar(key), is.list(update), length(update) > 0L,
            !is.null(names(update)), all(nzchar(names(update))), is.list(repair),
            !is.null(repair[["kind"]]))
  path <- fp_prov_path(cfg)
  if (!file.exists(path) || file.size(path) == 0)
    stop("provenance: no ", path, " to repair", call. = FALSE)
  before <- file.mtime(path)
  orig_bytes <- readBin(path, "raw", file.size(path))
  raw_before <- jsonlite::read_json(path, simplifyVector = FALSE)
  prov <- fp_prov_read(cfg)
  fp_prov_outputs_premise(cfg, key, names(update))
  ent <- prov[["landcover"]][[key]]
  new_out <- utils::modifyList(ent[["outputs"]], update)
  if (identical(new_out, ent[["outputs"]])) {
    message("Provenance: landcover[", key, "].outputs already as given -- nothing written")
    return(invisible(prov))
  }
  stamp <- ent[["run"]][["datetime_utc"]]
  repair$previous_datetime_utc <- stamp
  repair$datetime_utc <- stamp
  repair$repaired_utc <- format(Sys.time(), FP_PROV_TS_FMT, tz = "UTC")
  repair$previous_outputs <- ent[["outputs"]][names(update)]
  repair$previous_outputs_hash <- ent[["outputs_hash"]]
  upd <- prov
  upd[["landcover"]][[key]][["outputs"]] <- new_out
  upd[["landcover"]][[key]][["outputs_hash"]] <- fp_prov_hash(new_out)
  upd[["landcover"]][[key]][["run"]][["repairs"]] <- c(ent[["run"]][["repairs"]] %||% list(), list(repair))

  if (!identical(file.mtime(path), before)) {
    stop("provenance: ", basename(path), " changed while this run was writing it -- another ",
         "process is writing the same area. Run areas/species SEQUENTIALLY.", call. = FALSE)
  }
  fp_prov_write(cfg, upd)

  sans <- function(p) {
    e <- p[["landcover"]][[key]]
    e[["outputs"]] <- NULL; e[["outputs_hash"]] <- NULL; e[["run"]][["repairs"]] <- NULL
    p[["landcover"]][[key]] <- e
    fp_prov_sort(p)
  }
  raw_after <- jsonlite::read_json(path, simplifyVector = FALSE)
  a_ent <- raw_after[["landcover"]][[key]]
  if (!identical(sans(raw_before), sans(raw_after)) ||
      !identical(fp_prov_hash(a_ent[["outputs"]]), a_ent[["outputs_hash"]]) ||
      !identical(a_ent[["outputs"]][names(update)], lapply(update, function(v) v))) {
    writeBin(orig_bytes, path)
    stop("provenance: repairing landcover[", key, "].outputs changed more than its outputs and ",
         "repairs on disk; the original ", basename(path), " has been restored", call. = FALSE)
  }
  message("Provenance: landcover[", key, "].outputs ",
          paste(sprintf("%s %s -> %s", names(update), vapply(repair$previous_outputs, format, ""),
                        vapply(update, format, "")), collapse = "; "),
          " (", repair[["kind"]], ")")
  invisible(upd)
}

# --- Reconcile a landcover entry's stamp with its rasters (#126) --------------------------------
# The re-stamp is keyed on STATE, not on "this run repaired something": raster_strip-tags.R is
# idempotent, so after PR #85 a second run finds nothing to strip and could never backfill a stamp
# that keyed on its own repairs. Here: the late rasters (fp_prov_late_rasters) must each re-derive
# to the digest the record holds for them -- inputs.classified_content_sha256[<yr>] or
# outputs.transition_content_sha256 -- because a re-stamp says "these are still the bytes this
# record describes, written later". A missing digest refuses rather than matching: NA == NA is the
# failure toward pass that raster_strip-tags.R already guards against.
#
# State cannot say WHY a file is late. A `touch`, or a copy that lost mtimes, looks the same as a
# strip. So a late file that THIS invocation did not repair (`repaired`, full paths) re-stamps only
# when the caller says it is a backfill AND the file carries no stray tags; otherwise it refuses.
# The toolchain is recorded only when every late file was repaired by this invocation -- for a
# backfill it would be today's toolchain, not the one that rewrote the bytes.
#
# Returns a list: status ("current" | "restamp" | "would_restamp" | "refused"), late (basenames),
# stamp, reason. Never stops on a refusal: the caller decides the exit status.
fp_prov_reconcile_late <- function(cfg, key, repaired = character(0), backfill = FALSE,
                                   dry = FALSE, issue = 83L) {
  ent <- fp_prov_read(cfg)[["landcover"]][[key]]
  out <- function(status, late = character(0), stamp = NA_character_, reason = "")
    list(status = status, late = basename(late), stamp = stamp, reason = reason)
  if (is.null(ent)) return(out("refused", reason = paste0("no landcover[", key, "] entry")))
  late <- fp_prov_late_rasters(cfg$dir_out, key, ent)
  if (!length(late)) return(out("current"))

  rec_sha <- function(f) {
    b <- basename(f)
    if (b == "transition.tif") return(ent[["outputs"]][["transition_content_sha256"]] %||% NA_character_)
    yr <- sub("^classified_([0-9]{4})\\.tif$", "\\1", b)
    ent[["inputs"]][["classified_content_sha256"]][[yr]] %||% NA_character_
  }
  for (f in late) {
    want <- rec_sha(f)
    if (!is.character(want) || length(want) != 1L || is.na(want))
      return(out("refused", late, reason = paste0(basename(f), " has no recorded content digest")))
    got <- fp_raster_content_sha256(f)
    if (is.na(got) || !identical(got, want))
      return(out("refused", late, reason = paste0(
        basename(f), " no longer matches its recorded content digest -- the CONTENT moved, so a ",
        "re-stamp would bless it. Re-run the landcover step (run_area.R ", cfg$area, " 3)")))
  }
  others <- setdiff(normalizePath(late), normalizePath(repaired, mustWork = FALSE))
  if (length(others)) {
    if (!isTRUE(backfill))
      return(out("refused", late, reason = paste0(
        length(others), " late raster(s) were not repaired by this run (", 
        paste(basename(others), collapse = ", "), "). Nothing here says why they are late; if it ",
        "was an earlier container repair, re-run with BACKFILL=1")))
    dirty <- others[vapply(others, function(f) length(fp_rast_stray_tags(f)) > 0L, logical(1))]
    if (length(dirty))
      return(out("refused", late, reason = paste0(
        "backfill refused: ", paste(basename(dirty), collapse = ", "),
        " still carry stray tags, so they were not repaired")))
  }
  # Floored, the publish guard's arithmetic, never format()'s truncation.
  stamp <- format(as.POSIXct(floor(max(as.numeric(file.mtime(late)))), origin = "1970-01-01",
                             tz = "UTC"), FP_PROV_TS_FMT, tz = "UTC")
  if (isTRUE(dry)) return(out("would_restamp", late, stamp))
  repair <- list(kind = "container_strip", issue = as.integer(issue),
                 files = as.list(basename(late)))
  if (length(others)) {
    # No `toolchain_recorded` flag: `$toolchain` would partial-match it (measured -- the check read
    # FALSE where it asked for the absent toolchain). `backfilled` names the case instead.
    repair$backfilled <- TRUE
    repair$backfilled_utc <- format(Sys.time(), FP_PROV_TS_FMT, tz = "UTC")
  } else {
    # The REPAIR's writer, recorded here rather than via fp_toolchain(): this block predates #117's
    # gdal_terra/proj_terra in fp_toolchain() and is a published shape, so it is left as it is. The
    # rewrite goes through terra, which can link a different GDAL than sf (3.13.0 against 3.8.5).
    ver <- function(f) tryCatch(as.character(f()), error = function(e) NA_character_)
    repair$toolchain <- list(terra = ver(function() utils::packageVersion("terra")),
                             gdal_terra = ver(function() terra::gdal()))
  }
  fp_prov_restamp(cfg, key, stamp, repair)
  out("restamp", late, stamp)
}

# Canonical sha256 over a subtree: keys sorted at every level, no auto_unbox (so a length-1 and a
# length-2 field cannot serialize to different SHAPES and hash apart for that reason alone),
# digits = NA so no float is silently rounded before hashing.
fp_prov_hash <- function(x) {
  if (is.null(x)) return(NA_character_)
  txt <- as.character(jsonlite::toJSON(fp_prov_sort(x), auto_unbox = FALSE, null = "null",
                                       na = "null", digits = NA))
  paste0("sha256:", digest::digest(txt, algo = "sha256", serialize = FALSE))
}

# --- Raster content digest ---------------------------------------------------------------------
# The CONTENT pin: a digest over the CELL VALUES and the geometry that makes them mean something,
# never over the file's bytes.
#
# Why it exists at all: io-lulc item ids are `<tile>-<year>`, a deterministic function of tile and
# year, and the items carry no `created` or `updated` property (verified live). If Planetary
# Computer re-derives a year IN PLACE, every id and every href is unchanged and an id-based hash is
# identical. The ids still belong in the record -- they name what was read -- but they are an
# IDENTITY, not a fingerprint, and only a digest of the raster can fail when the upstream moves.
#
# Why it is not a file hash any more (#64). It used to be `digest(file = path)`, on the recorded
# claim that terra's GeoTIFF writes are byte-deterministic. That holds WITHIN ONE TOOLCHAIN and
# fails across two. Measured across two machines running the identical commit against the same
# database: 28,291,615 cells per year, ZERO differing, and three different digests -- the files
# differing by exactly 10,028 bytes, all of it TIFF tag 42112 (`GDAL_METADATA`), which the older
# terra fills with the gdalcubes NetCDF attributes and the newer one drops.
#
# TWO NORMALIZATIONS, AND THE SECOND IS THE ONE NOBODY EXPECTS. `terra::readValues()` does not
# promise a storage type. Measured on ONE terra (1.9.34), the SAME file, changing nothing but
# whether GDAL is allowed to read its `.aux.xml` sidecar:
#
#   GDAL_PAM_ENABLED unset -> storage.mode "double",  NaN 324891, NA 324891
#   GDAL_PAM_ENABLED=NO    -> storage.mode "integer", NaN 0,      NA 324891
#
# That sidecar is written by GDAL as a side effect of anyone opening the file, so the storage type
# of a raster's values depends on who has looked at it. (The two sides of the #63 cross-machine
# comparison differed in exactly that way -- one had a sidecar, the copied one did not. Whether the
# terra version ALSO matters was never isolated, so do not claim it does.)
#
#   storage.mode(v) <- "double"   turns NA_integer_ into NA_real_ but leaves NaN as NaN, so the
#                                 vectors are still not identical() and the digests still disagree
#   v[is.na(v)] <- NA_real_       collapses both, because is.na() is TRUE for NaN too
#
# The first alone is not enough, and the gap is invisible to every value comparison -- all.equal()
# says TRUE, `sum(a != b, na.rm = TRUE)` is 0, and the NA counts match. Only identical() separates
# them. Do not simplify either line away: `provenance-check.R` §5c asserts both, in pure R.
#
# `block_rows` IS PART OF THE CONTRACT, not a tuning knob: the digest is over per-block hashes, so
# changing it changes every hash. It is a fixed constant rather than something derived from
# terra::blocks() or free memory, because either would make the digest depend on the machine --
# which is the whole defect being fixed here. Streaming at all is what keeps a whole-WSG raster off
# the heap, and the number that makes it non-optional is the WORST case, not the fixture: BULK's
# classified grid is 11552 x 14651 = 169.3M cells, 1.35 GB read whole, against ~47 MB per 512-row
# block. neexdzii's 28.3M cells (226 MB) is the small one.
#
# Cost, measured: 1.16 s for 28,291,615 cells, against a step 3 that runs for minutes.
# The two normalizations, factored out so they can be exercised with no raster and no GDAL at all.
# Keeping them inline made them untestable: a fixture that writes two files and reads both with the
# same terra in the same process gets the same storage type on both sides, so BOTH lines could be
# deleted and every assertion still passed. Measured -- that is exactly what the first version of
# `provenance-check.R` §5c did.
fp_norm_block <- function(v) {
  v <- as.double(v)             # integer and double serialize differently
  # THIRD line, added by #65 and MEASURED rather than reasoned about. `identical(-0, 0)` is TRUE in
  # R, so the obvious assumption is that a signed zero cannot matter -- and the assertion written to
  # state that premise went RED: digest() hashes serialized BYTES, and the two zeros do not share
  # them. That is a live axis for the float rasters #65 adds (a warped DEM interpolating to exactly
  # sea level, a 0/1 valley mask) and unreachable for the Int8 landcover, which is why it went
  # unnoticed until a float raster entered the record. `which()` rather than a logical index because
  # `v == 0` is NA where v is NA, and R refuses an NA subscript in an assignment.
  v[which(v == 0)] <- 0
  v[is.na(v)] <- NA_real_       # is.na() is TRUE for NaN too, so this collapses NaN and NA_real_
  v
}
# On the two lines above, honestly: the SECOND subsumes the first. Assigning a double into a vector
# promotes it whatever the index selects, so `v[is.na(v)] <- NA_real_` coerces an integer vector to
# double even when there is nothing to assign. Measured -- deleting the cast breaks no assertion,
# and §5d says so rather than pretending otherwise. The cast stays because the invariant should not
# depend on a subassignment side effect: change the sentinel to a logical `NA` some day and the
# coercion silently disappears with it. What IS independently provable is the second line, and the
# third. RE-MEASURED after #65 added the signed-zero line and the float premises -- the old figures
# (2 and 3) described the pre-#65 guard and were stale the moment those assertions landed, which is
# the standing hazard of putting numbers in a comment:
#
#   delete the NA collapse        -> 3 FAILs
#   delete the signed-zero line   -> 1 FAIL
#   delete the as.double() cast   -> 0 FAILs   (subsumed; see above)
#   delete all three              -> 5 FAILs
#
# The file's persuasiveness rests on these being checkable, so they are re-measured rather than
# carried forward. Reproduce with a mutated copy of this file against provenance-check.R.

# `x` is a PATH or a SpatRaster (#65). The object form exists because flooded::fl_dem_aoi() returns
# the cropped DEM in memory and never writes it, so a path-only digest would mean writing 6.5M cells
# out just to read them back -- putting an encoder back in the path #64 removed. Measured: path,
# file-backed object and forced-in-memory object all produce the SAME digest, and the path form is
# byte-identical to the pre-#65 implementation, so every landcover digest already recorded stays
# valid.
#
# THE AGREEMENT HAS A PRECONDITION: the file must round-trip the in-memory values EXACTLY. Writing
# float64 values at FLT4S truncates them, so the file and the object then digest apart -- correctly,
# because they hold different numbers. That is a lossy write, not a defect here, and it cannot arise
# in this pipeline (the step-2 DEM cache writes FLT8S and checks the round trip, #122). provenance-check.R
# 5c asserts both halves, on a float fixture, so the claim above is true as written rather than true
# of the one Int8 raster it was first measured on.
fp_raster_content_sha256 <- function(x, block_rows = 512L) {
  # ABSENCE FIRST, and it is ONE contract for both forms: NA means "there was no raster to digest".
  # viol_coverage already reads a path-form NA that way ("the writer produced nothing"), so the
  # object form must not invent a second meaning. NULL is the object form's absence -- what a
  # producer holds when the step it came from was skipped. A SpatRaster itself cannot be empty;
  # terra refuses to construct one ("[rast] ncols < 1"), measured, so there is no 0-cell case to
  # guard and pretending otherwise would be an unreachable branch dressed as care.
  if (is.null(x)) return(NA_character_)
  # TYPE DISPATCH BEFORE THE FILE GUARD. file.exists() on an S4 SpatRaster is not a graceful FALSE,
  # so the absent-file test cannot stay at the top once this accepts an object.
  if (inherits(x, "SpatRaster")) {
    r <- x
  } else {
    if (!is.character(x) || length(x) != 1L || is.na(x)) return(NA_character_)
    if (!file.exists(x) || file.size(x) == 0) return(NA_character_)
    r <- terra::rast(x)
  }
  # Geometry is part of the content: the same values on a different grid are not the same
  # landcover. Fixed precision so a float's printed representation cannot move the hash.
  # An absent authority code must not hash as the literal string "NA": two genuinely different
  # code-less CRSs would then collide, and the header exists precisely to make grid identity part
  # of the content. Fall back to the full WKT -- same reasoning as fp_pkg_stamp's "a confident wrong
  # SHA is worse than NA", one field over.
  #
  # Naming the tradeoff rather than hiding it: WKT is a ~1.4 kB, 39-line string that PROJ renders,
  # so a code-less CRS COULD make the digest PROJ-version-dependent -- the machine dependence this
  # function exists to remove. It is still strictly better than a silent collision between two
  # different projections, and it is unreachable for the rasters this pipeline writes (gdalcubes
  # attaches an authority code; measured EPSG:32609 on every classified raster). If a code-less CRS
  # ever does turn up here, the right fix is to make it an error, not to hash more text.
  code <- terra::crs(r, describe = TRUE)$code
  crs_id <- if (length(code) == 1L && !is.na(code) && nzchar(code)) paste0("EPSG:", code)
            else paste0("WKT:", terra::crs(r))
  hdr <- paste(c(dim(r),
                 sprintf("%.9f", as.vector(terra::ext(r))),
                 crs_id,
                 sprintf("%.9f", terra::res(r))), collapse = "|")
  terra::readStart(r)
  on.exit(terra::readStop(r), add = TRUE)
  nr <- terra::nrow(r)
  parts <- character(0)
  i <- 1L
  while (i <= nr) {
    n <- min(block_rows, nr - i + 1L)
    v <- terra::readValues(r, row = i, nrows = n)
    parts <- c(parts, digest::digest(fp_norm_block(v), algo = "sha256",
                                     # Pin the serialization format. digest hashes R's serialized
                                     # bytes, and `serializeVersion` is a base option any .Rprofile
                                     # can set; measured, version 3 gives a different digest for
                                     # identical cells and embeds the native encoding in the header,
                                     # making the hash locale-dependent. This function exists to be
                                     # machine-independent, so the format cannot be left to a option.
                                     serializeVersion = 2L))
    i <- i + n
  }
  paste0("sha256:", digest::digest(paste0(hdr, "|", paste(parts, collapse = "")),
                                   algo = "sha256", serialize = FALSE))
}

# --- Table content digest (the network's segment set) --------------------------------------------
# The non-geometric sibling of fp_raster_content_sha256 (#65). The network is a vector layer, and
# hashing vector GEOMETRY is deferred to #72 for good reasons -- a GeoPackage layer has no
# guaranteed row order and carries floating-point coordinates, so a naive digest churns for reasons
# that are not real changes. None of that applies to a digest over ATTRIBUTES with an explicit
# ordering and an explicit number format, which is what this is.
#
# THE KEY IS NOT `id_segment`, and that is a deliberate departure from #65's own wording. CLAUDE.md
# flags id_segment by name as a value "numbered per group during generation": if link renumbers on
# a rebuild, this digest churns on every BUILD and the byte-stability the field exists to provide is
# gone. `(blue_line_key, downstream_route_measure)` is FWA-native, generation-independent, and is
# already the key `cfg$subset` uses to name a reach. Measured on neexdzii: 1915 rows, 1915 distinct
# composites, no NAs.
#
# The VALUE columns are the ones step 2 actually consumes -- `fl_valley_confine()` reads
# `upstream_area_ha` for the bankfull regression and `map_upstream` for precipitation. A network
# with the same accessible segment set but different upstream areas produces a DIFFERENT floodplain,
# and must not hash the same.
#
# FIXED-FORMAT TEXT, never R serialization and never paste()/as.character(). Two session options
# would otherwise reach the digest, which is the same class as the serializeVersion pin above:
#   `options(scipen)` decides whether a large number renders as scientific notation, and
#   RPostgres` `bigint=` decides whether an int8 column arrives as integer, double or integer64 --
#   three different as.character() paths for one value.
# One rule for every numeric, "%.6f", so there is no integer-vs-double branch to get wrong.
#
# ORDERING IS RADIX, i.e. C-locale. The default order() on character collates in the session
# locale, so two machines with different LC_COLLATE would sort the same rows differently and digest
# apart with identical data -- machine dependence, in a function that exists to remove it.
fp_table_content_sha256 <- function(df, key_cols, value_cols) {
  cols <- c(key_cols, value_cols)
  miss <- setdiff(cols, names(df))
  if (length(miss)) {
    stop("fp_table_content_sha256: column(s) not in the table: ", paste(miss, collapse = ", "),
         call. = FALSE)
  }
  # NUMERIC ONLY, and it is a refusal rather than a fallback. A character branch would silently
  # take the other path if a driver setting changed a column's R type -- RPostgres' `bigint=` has
  # four modes and one of them is "character" -- and the digest would move with no data change and
  # nothing to see. A caller that genuinely wants to digest text should decide the rendering
  # deliberately rather than inherit one from a connection option.
  fmt <- function(nm, v) {
    if (!is.numeric(v)) {
      stop("fp_table_content_sha256: column '", nm, "' is <", paste(class(v), collapse = "/"),
           ">, not numeric. This digest renders every field with sprintf(\"%.6f\") so that no ",
           "session or driver option can move it; a text column has no such guarantee.",
           call. = FALSE)
    }
    out <- sprintf("%.6f", as.numeric(v))
    out[is.na(v)] <- "NA"     # explicit, so an NA cannot render as the empty string
    out
  }
  # df[[col]] rather than df[cols]: an sf object's geometry column is STICKY under [ , so
  # subsetting an sf by column names hands back geometry nobody asked for.
  key <- do.call(paste, c(lapply(key_cols,   function(k) fmt(k, df[[k]])), sep = "\x1f"))
  val <- do.call(paste, c(lapply(value_cols, function(k) fmt(k, df[[k]])), sep = "\x1f"))
  # Sort the WHOLE LINE, not the key. Ordering by key alone leaves ties in whatever order the query
  # returned them, so two rows sharing a composite key would digest differently depending on
  # database row order -- and the SELECT in 01 has no ORDER BY. Uniqueness is measured on ONE area
  # (neexdzii, 1915/1915), which is exactly the unrepresentative-sample shape CLAUDE.md warns about
  # for per-tenant keys; sorting the line removes the need to be right about it. For a genuinely
  # unique key the permutation is identical, so this changes no digest already recorded -- measured
  # against neexdzii and bulk.
  line <- sort(paste(key, val, sep = "\x1f"), method = "radix", na.last = TRUE)
  # The header carries the row count and the column set, so an EMPTY table digests to something
  # distinguishable rather than to the digest of an empty string, and so a digest taken over a
  # different column set can never collide with this one.
  hdr <- paste0("n=", nrow(df), "|cols=", paste(cols, collapse = ","))
  paste0("sha256:", digest::digest(paste0(hdr, "\n", paste(line, collapse = "\n")),
                                   algo = "sha256", serialize = FALSE))
}

# --- Habitat table content digest (#104) ---------------------------------------------------------
# One fp_table_content_sha256() per species, keyed by FWA position, combined in species order.
# Per species because the digest is numeric-only by contract and `species` is text: rendering the
# code as a number would be a second encoding of it. The flags are logical in the table and digested
# as 0/1; NA stays NA.
FP_HABITAT_KEY <- c("blue_line_key", "downstream_route_measure")
FP_HABITAT_VAL <- c("upstream_route_measure", "stream_order", "length_metre", "accessible",
                    "spawning", "rearing", "lake_rearing", "wetland_rearing")
fp_habitat_content_sha256 <- function(df) {
  if (!"species" %in% names(df)) stop("fp_habitat_content_sha256: no `species` column", call. = FALSE)
  df <- as.data.frame(df)
  for (k in FP_HABITAT_VAL) if (is.logical(df[[k]])) df[[k]] <- as.numeric(df[[k]])
  sps <- sort(unique(as.character(df$species)), method = "radix")
  parts <- vapply(sps, function(sp) {
    paste0(sp, "=", fp_table_content_sha256(df[df$species == sp, , drop = FALSE],
                                            FP_HABITAT_KEY, FP_HABITAT_VAL))
  }, character(1), USE.NAMES = FALSE)
  paste0("sha256:", digest::digest(paste0("n=", nrow(df), "\n", paste(parts, collapse = "\n")),
                                   algo = "sha256", serialize = FALSE))
}

# --- Record absence as absence ---------------------------------------------------------------
# An OMITTED key reads as "not implemented"; a NULL one reads as "we looked and there was not
# one", and only the second is true. #33 requires this explicitly for `run_uid`, which a link
# schema predating link#262 does not have.
fp_prov_null_fill <- function(x, keys) {
  x <- as.list(x %||% list())
  for (k in keys) if (is.null(x[[k]])) x[[k]] <- NA
  x
}

# --- JSON-safe scalars ------------------------------------------------------------------------
# A DBI row is not JSON. Two columns in link's log need care:
#
#   timestamptz -> POSIXct. Serialized as-is, jsonlite formats it in the SESSION's timezone, so
#   the same row would produce different bytes on two machines and the determinism check would
#   fail for a reason that is not a content change. Forced to UTC ISO 8601, matching #33's
#   "run datetime in UTC (absolute, not relative)".
#
#   text[] (species, wsg_upstream) -> class `pq__text`, which is NOT a list: `is.list()` is FALSE
#   and `length()` is 1, so every type branch below skips it and jsonlite aborts the whole write
#   with "No method asJSON S3 class: pq__text". MEASURED against fresh.log, not assumed -- the
#   first draft of this function asserted in a comment that text[] arrives as a one-element list,
#   which is what the DBI docs suggest and not what RPostgres does. RPostgres names every array
#   type this way (`pq__int4`, `pq__float8`, ...), so match the prefix rather than the one class
#   that happened to appear. `x[[1]]` is the character vector inside.
#
# `auto_unbox` would turn a length-1 vector into a scalar and a length-2 into an array, so a
# single-species area and a two-species area would disagree on the SHAPE of the same field. The
# array-valued fields are marked with I() to hold the array shape at every length.
fp_prov_scalar <- function(x) {
  if (inherits(x, c("POSIXct", "POSIXt"))) {
    return(if (is.na(x)) NA_character_ else format(x, "%Y-%m-%dT%H:%M:%SZ", tz = "UTC"))
  }
  if (inherits(x, "Date")) return(if (is.na(x)) NA_character_ else format(x, "%Y-%m-%d"))
  # RPostgres array column. Both edge cases below occur in fresh.log today (2 rows with an empty
  # array, 1 with SQL NULL), so neither is hypothetical.
  if (any(grepl("^pq__", class(x)))) {
    inner <- tryCatch(x[[1]], error = function(e) NULL)
    if (is.null(inner) || length(inner) == 0L || all(is.na(inner))) return(NA)
    return(fp_pg_array(as.character(inner)))
  }
  if (is.list(x)) {
    if (length(x) == 1L && !is.list(x[[1]])) {
      inner <- x[[1]]
      return(if (length(inner) == 0L) NA else I(as.character(inner)))
    }
    return(lapply(x, fp_prov_scalar))
  }
  if (length(x) > 1L) return(I(x))
  x
}

# Parse a Postgres array LITERAL into a character vector.
#
# RPostgres hands `text[]` back unparsed: `x[[1]]` is the single string `"{BT,CH,CO}"`, braces and
# all. Measured -- the first fix here unwrapped the pq__text correctly and then serialized
# `["{BT,CH,CO}"]`, a JSON array of one literal-brace string. It no longer errored, which is why
# it needed the values looked at rather than the absence of an exception trusted.
#
# Elements are comma-separated; any element containing a comma, brace, quote or space is
# double-quoted with backslash escaping. Our data is identifier codes, but split on unquoted
# commas anyway -- a naive strsplit would silently corrupt the first element that is not.
fp_pg_array <- function(txt) {
  if (length(txt) != 1L || is.na(txt)) return(NA)
  if (!grepl("^\\{.*\\}$", txt)) return(I(txt))         # not an array literal; pass through
  body <- substr(txt, 2, nchar(txt) - 1)
  if (!nzchar(body)) return(NA)                          # `{}` -- an empty array is an absence
  out <- character(0); cur <- ""; inq <- FALSE; esc <- FALSE
  for (ch in strsplit(body, "", fixed = TRUE)[[1]]) {
    if (esc)            { cur <- paste0(cur, ch); esc <- FALSE }
    else if (ch == "\\") esc <- TRUE
    else if (ch == "\"") inq <- !inq
    else if (ch == "," && !inq) { out <- c(out, cur); cur <- "" }
    else                 cur <- paste0(cur, ch)
  }
  out <- c(out, cur)
  out[out == "NULL"] <- NA_character_                    # an unquoted NULL element
  I(out)
}

# --- Package version + git SHA ---------------------------------------------------------------
# Four tiers, and `sha_source` names which one answered so an NA is DIAGNOSABLE rather than mute.
# Mirrors link's .lnk_pkg_git_sha() (link/R/lnk_stamp.R:264) and adds the tier that actually
# resolves here: measured on this machine, link/drift/flooded are all RemoteType=local with a NULL
# RemoteSha, and find.package() on a local install returns the LIBRARY path whose parent is not
# the checkout -- which is why every stamp in this repo reads "(sha NA)".
#
#   1. <PKG>_GIT_SHA env var      -- explicit override, same contract link honours
#   2. DESCRIPTION RemoteSha      -- set by pak/remotes GitHub installs (link#264's tier)
#   3. .git walk from find.package() -- resolves under devtools::load_all()
#   4. .git walk of <PKG>_DIR or ~/Projects/repo/<pkg> -- the local-install case
#
# `dirty` is NA when git could not answer. It must NEVER collapse to FALSE: "git failed" is not
# "nothing changed", and a SHA recorded against a dirty tree is a lie.
fp_pkg_stamp <- function(pkg) {
  ver <- suppressWarnings(
    tryCatch(as.character(utils::packageVersion(pkg)), error = function(e) NA_character_))

  env_sha <- Sys.getenv(paste0(toupper(pkg), "_GIT_SHA"), "")
  if (nzchar(env_sha)) {
    return(list(version = ver, sha = env_sha, sha_source = "env", dirty = NA))
  }

  remote <- suppressWarnings(
    tryCatch(utils::packageDescription(pkg)$RemoteSha, error = function(e) NULL))
  # Shape-check it: a CRAN/PPPM install puts a VERSION STRING in RemoteSha, not a SHA. Measured
  # while writing this -- sf reports RemoteSha = "1.1-2", which published as a git SHA is a
  # wrong-shaped value nothing downstream could resolve. Require hex.
  if (!is.null(remote) && length(remote) == 1L && grepl("^[0-9a-f]{7,40}$", remote)) {
    # A GitHub install is a pinned tarball: there is no working tree to be dirty.
    return(list(version = ver, sha = remote, sha_source = "RemoteSha", dirty = FALSE))
  }

  # A checkout is only evidence about the INSTALLED package if the two are the same version.
  # Measured on this machine while writing this: ~/Projects/repo/link is 0.49.0 and the installed
  # link is 0.47.3, so the checkout SHA describes code that did not run. Recording it would be a
  # confident lie, which is strictly worse than NA -- an NA prompts a question, a wrong SHA does
  # not. Presence of a checkout is not provenance of the install.
  repo <- fp_pkg_repo_dir(pkg)
  if (!is.null(repo)) {
    repo_ver <- fp_desc_version(repo)
    if (!is.na(ver) && !is.na(repo_ver) && identical(repo_ver, ver)) {
      st <- fp_git_state(repo)
      if (!is.na(st$sha)) {
        return(list(version = ver, sha = st$sha, sha_source = st$source, dirty = st$dirty))
      }
    } else if (!is.na(repo_ver)) {
      # A CLOSED VOCABULARY, and the reason is #65 rather than tidiness. This used to interpolate
      # the checkout PATH and the checkout's VERSION into the string -- both machine-local, both
      # inside the half that is hashed. Measured live: every floodplain and landcover entry in
      # data/neexdzii carried "unresolved (checkout at /Users/<user>/Projects/repo/flooded is
      # 0.6.0, installed is 0.5.0)", and #63 measured two machines disagreeing on that string alone
      # while every substantive field matched. It makes the cross-machine criterion UNREADABLE: a
      # genuine content difference and a sibling checkout being one release ahead produce the same
      # observation. The diagnostic is still worth having -- it goes to the console, where naming a
      # path costs nothing.
      message("  provenance: ", pkg, " checkout at ", repo, " is ", repo_ver, ", installed is ",
              ver, " -- SHA unresolved (versions disagree)")
      return(list(version = ver, sha = NA, dirty = NA,
                  sha_source = "unresolved_version_mismatch"))
    }
  }
  list(version = ver, sha = NA, sha_source = "unresolved", dirty = NA)
}

# Version field of a checkout's DESCRIPTION, or NA. Read with read.dcf rather than a grep so a
# continuation line or an unexpected field order cannot produce a plausible wrong answer.
fp_desc_version <- function(dir) {
  f <- file.path(dir, "DESCRIPTION")
  if (!file.exists(f)) return(NA_character_)
  v <- tryCatch(unname(read.dcf(f, fields = "Version")[1, 1]), error = function(e) NA_character_)
  if (is.na(v)) NA_character_ else as.character(v)
}

# Candidate checkout for a package, most specific first. Returns NULL when none is a git repo.
fp_pkg_repo_dir <- function(pkg) {
  env_dir <- Sys.getenv(paste0(toupper(pkg), "_DIR"), "")
  lib <- tryCatch(find.package(pkg, quiet = TRUE), error = function(e) character(0))
  cands <- c(if (nzchar(env_dir)) env_dir,
             lib, if (length(lib)) dirname(lib),
             path.expand(file.path("~", "Projects", "repo", pkg)))
  for (d in cands) {
    if (nzchar(d) && dir.exists(d) && file.exists(file.path(d, ".git"))) return(d)
  }
  NULL
}

# git state for a checkout. system2() shell-quotes the COMMAND but pastes ARGS raw, so every path
# is shQuote()d -- an unquoted path with a space is re-split by the shell and the command returns
# nothing, which reads as "not a checkout" and skips silently.
#
# Read the STATUS, not just the output: stdout = TRUE discards it, so length(out) == 0 conflates
# "git failed" with "there was nothing to report". And Sys.which() is checked FIRST because
# system2() RAISES when the command does not exist rather than returning a status.
fp_git_state <- function(dir) {
  none <- list(sha = NA_character_, dirty = NA, source = "unresolved")
  if (!nzchar(Sys.which("git"))) return(none)
  git <- function(args) {
    err <- tempfile(); on.exit(unlink(err), add = TRUE)
    out <- suppressWarnings(
      system2("git", c("-C", shQuote(dir), args), stdout = TRUE, stderr = err))
    if (!is.null(attr(out, "status")) && attr(out, "status") != 0) return(NULL)
    out
  }
  sha <- git(c("rev-parse", "HEAD"))
  if (is.null(sha) || !length(sha) || !nzchar(sha[1])) return(none)
  # `git status --porcelain` is empty for BOTH a clean tree and an aborted command, so trust
  # emptiness only after the exit status says the command succeeded.
  st <- git(c("status", "--porcelain", "--untracked-files=no"))
  list(sha = sha[1],
       dirty = if (is.null(st)) NA else length(st) > 0,
       source = "git")
}

# --- Landcover fingerprint from the resolved STAC items ---------------------------------------
# THE point of #33. `stac_cache_key()` -- which the issue originally named -- hashes the AOI and
# the request parameters and NOTHING about the items returned, so it is a fingerprint of the
# REQUEST: if Planetary Computer re-ingests io-lulc-annual-v02 the key is unchanged and the stale
# cache is served. That is precisely the drift this issue exists to catch. The resolved item ids
# are the content pin, and drift has attached them as `attr(result, "stac_items")` since its first
# commit, so this needs no upstream change.
#
# Three things this has to get right, each measured against the live collection:
#
#   1. GROUP BY start_datetime, NOT datetime. io-lulc items carry properties$datetime = NULL and
#      use start_datetime/end_datetime. Grouping by `datetime` yields empty groups SILENTLY, and
#      an empty group is indistinguishable from a year the AOI does not cover. provenance-check.R
#      reports a zero-id year for exactly this reason.
#   2. KEEP ONLY THE REQUESTED YEARS. drift searches min(years)-01-01/max(years)-12-31, so a
#      2017/2020/2023 fetch returns seven items and reads three. Recording all seven would claim
#      inputs that never reached the output.
#   3. RECORD WHETHER THE LIST IS COMPLETE. drift calls get_request() with no items_fetch(), so
#      this is ONE PAGE. Planetary Computer returns no numberMatched (measured: the response
#      carries type/links/features/numberReturned only), so the only honest completeness test is
#      the presence of a rel="next" link. A partial list published as complete is worse than none.
#
# NO HREFS, EVER. drift signs the items (rstac::items_sign) before attaching them, so every asset
# href carries a short-lived SAS token. Ids and the year only; provenance-check.R greps for a
# credential-shaped query parameter and fails if one reaches the file.
fp_prov_stac_items <- function(items, years) {
  years <- as.character(sort(unique(as.integer(years))))
  blank <- list(item_ids = stats::setNames(rep(list(character(0)), length(years)), years),
                item_hash = NA_character_, item_ids_complete = NA)
  feats <- items$features
  if (is.null(feats) || !length(feats)) return(blank)

  yr <- vapply(feats, function(f) {
    p <- f$properties
    dt <- p[["start_datetime"]] %||% p[["datetime"]] %||% ""
    if (nzchar(dt)) substr(dt, 1, 4) else NA_character_
  }, character(1))
  ids <- vapply(feats, function(f) as.character(f$id %||% NA_character_), character(1))

  by_year <- lapply(years, function(y) sort(unique(ids[!is.na(yr) & yr == y & !is.na(ids)])))
  names(by_year) <- years

  # One scalar a consumer can compare. Sorted and year-labelled so the hash is a function of the
  # content, never of the order the API happened to return.
  payload <- paste(unlist(lapply(years, function(y)
    paste0(y, "=", paste(by_year[[y]], collapse = ",")))), collapse = "\n")

  list(item_ids = lapply(by_year, function(v) if (length(v)) I(v) else character(0)),
       item_hash = paste0("sha256:", digest::digest(payload, algo = "sha256", serialize = FALSE)),
       item_ids_complete = !fp_stac_has_next(items))
}

# TRUE when the response advertises another page. Treated as "incomplete" only on a positive
# signal: an absent links array means no next link, which is a complete single page.
fp_stac_has_next <- function(items) {
  lk <- items$links
  if (is.null(lk) || !length(lk)) return(FALSE)
  any(vapply(lk, function(l) identical(l[["rel"]], "next"), logical(1)))
}

# --- Run-event block ---------------------------------------------------------------------------
# UTC and absolute, per #33. Every field here is free to vary between reruns; nothing here may
# leak into `inputs`, and provenance-check.R fails if it does.
fp_prov_run <- function(...) {
  c(list(datetime_utc = format(Sys.time(), "%Y-%m-%dT%H:%M:%SZ", tz = "UTC")), list(...))
}

# --- The raster toolchain, recorded in `run` and NOT in `inputs` --------------------------------
# terra, sf and GDAL are what actually write and read every raster and vector this pipeline
# produces, and until #64 none of them appeared in the record at all -- only link, flooded, drift
# and fresh. So when two machines produced identical rasters with different digests, the one
# difference that explained it was the one thing provenance did not carry.
#
# It goes in `run`, deliberately, and this is not a filing convenience. `inputs` is hashed. A terra
# version legitimately differs between two machines that agree on every cell, so putting it in
# `inputs` would move `inputs_hash` across machines -- reintroducing exactly the cross-machine churn
# #64 exists to remove, one field over. `run` is the run event and is not hashed: it makes a digest
# change DIAGNOSABLE without making it INEVITABLE. That is #33's inputs/run split doing its job.
fp_toolchain <- function() {
  ver <- function(p) tryCatch(as.character(utils::packageVersion(p)),
                              error = function(e) NA_character_)
  soft <- tryCatch(sf::sf_extSoftVersion(), error = function(e) character(0))
  pick <- function(k) if (k %in% names(soft)) unname(soft[[k]]) else NA_character_
  # GEOS and PROJ arrive in the same call for free, and the floodplain section's outputs ARE
  # geometry -- a PROJ change moves a reprojection the same way a GDAL change moves an encoder.
  #
  # `gdal`/`geos`/`proj` are sf's, and sf writes every vector. They are not what warps the DEM:
  # fl_dem_aoi() reprojects through terra, and terra can link a different GDAL and PROJ in the same
  # session (measured 2026-10-13 on one machine: sf GDAL 3.8.5 / PROJ 9.5.1, terra GDAL 3.13.0 /
  # PROJ 9.8.1). PROJ 9.8.1's NAD83(CSRS)->NAD83 operation moved the published DEM grid ~1.3 m while
  # this record named sf's 9.5.1 (#117). So terra's own pair rides beside them as `gdal_terra` /
  # `proj_terra` (`gdal_terra` is the name the in-place repair record already uses). sf's `proj` still matters to
  # the DEM: fl_dem_aoi() (flooded 0.7.0) picks its source read window with an unpinned
  # sf::st_transform(), so sf's PROJ can move which edge cells are read. Step 3's rasters are
  # warped by gdalcubes, whose GDAL is recorded nowhere yet (#80); here it links the same system
  # libraries as terra, which is a fact about this machine, not a guarantee.
  tg <- tryCatch(terra::gdal(lib = "all"), error = function(e) NULL)
  tpick <- function(k) if (!is.null(tg) && k %in% names(tg)) as.character(tg[[k]][1]) else NA_character_
  list(terra = ver("terra"), sf = ver("sf"),
       gdal = pick("GDAL"), geos = pick("GEOS"), proj = pick("PROJ"),
       gdal_terra = tpick("gdal"), proj_terra = tpick("proj"))
}
