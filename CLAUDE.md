# floodplains

Reusable floodplain delineation + land cover change detection across BC watershed groups.
Centralizes the workflow first built in `restoration_wedzin_kwa_2024` (Neexdzii Kwa) so it runs
per-area from one codebase. See `README.md` for the full design.

## Core principle

**Method in packages, driver in this repo.** The modelling lives in `link` (network),
`flooded` (VCA floodplain), `drift` (STAC LULC + transition). This repo is a thin, config-driven
driver + provenance layer. Do NOT re-implement package logic here — extend the package.

## Layout

- `scripts/floodplain_lcc/01-03` — the generalized pipeline. Each defines one config-driven step
  function taking a single `cfg`: `fp_network(cfg)` (01), `fp_floodplain(cfg)` (02), `fp_lulc(cfg)`
  (03). Zone-stratified LULC + sub-basin prioritization are possible future steps — not yet built.
- `scripts/run_area.R` — top-level runner: `Rscript scripts/run_area.R <area> [steps]`. Builds one
  `cfg` via `fp_read_config(area)` and dispatches the step functions. Steps default `1,2,3`.
- `scripts/run_areas.sh` — thin multi-area loop (per-area soft-fail + timestamped logs).
- `scripts/run_region.R` — batch runner over a region of watershed groups (`config/regions/<region>.yml`):
  a pre-pass resolves one species per WSG (first in the ordered `species` preference modelled at
  `order ≥ min_order`, via province-wide `fresh.streams_vw_bcfp`) — or, for a `network: whole`
  region (#125), skips species and counts each group's segments in `network_source`.streams, so a
  group the schema lacks is a loud SKIP rather than a step-1 failure — reconciles each group's config,
  runs the pipeline per-WSG (soft-fail + log), and writes a coverage CSV. Resumable — a group whose
  primary scenario's `lulc_summary_<sp>_ff04.rds` exists is skipped (`FORCE=1` redoes). Not the
  shared `lulc_summary.rds`: that is last-writer-wins across species, so another species' success
  would mark a group done whose own step 3 died before its composition (#108). The cache also
  refuses a primary floodplain record whose `flooded` version is below 0.7.0 or absent
  (`fp_region_cache_stale`, #117): file presence alone read DUNC's 2026-10-12 run on the pre-pin grid
  as complete. It also refuses a group whose `network[<sp><order>]` record read another schema or
  another `min_order` than the reconciled config (`fp_region_cache_moved`). That is read from the
  record, not from this run's reconciliation diff, because every config is written before the first
  child runs and a resume would see no diff. And it refuses a landcover record older than the network
  or primary floodplain record beneath it (`fp_region_cache_unordered`; the step-3 time is
  `run.repairs[[1]].previous_datetime_utc` when #126 has re-stamped it). **Files sitting together on
  disk are not one run:** steps 1, 2 and 3 write their records at different times, so a direct
  `run_area.R <area> 1,2`, or a step 3 killed in its STAC fetch, leaves new records beside the old
  summary. `fp_region_cache_reason()` is the one verdict. A group chosen to re-run also has its primary
  summary removed before the child starts. Took three review rounds (#125), each finding the
  previous fix's hole; it ended by enumerating every writer of the records the cache reads.
  `scripts/floodplain_lcc/fp_region.R` holds
  `fp_wsg_subbasin` (the whole-WSG sub-basin = group polygon).
- `config/<area>/` — per-area config: `area.yml` + `flood_scenarios.csv` (+ optional `break_points.csv`;
  absent ⇒ whole-WSG single sub-basin = group polygon, present ⇒ interior sub-basins).
- `config/regions/<region>.yml` — a region = a named set of WSGs + EITHER an ordered `species`
  preference OR `network: whole` (#125; every region is whole today). `fp_region_mode()` decides
  which and refuses a file mixing them: whole takes no `species:`, requires `network_source`, and
  `attribute_by` must be absent or `blue_line_key`. In whole mode the region owns `species: all`,
  `attribute_by: blue_line_key` and `min_order` (default 2, the #110 floor); `fp_region_owned()` is
  the one constructor, used by the runner and both checks.
  `run_region.R` **reconciles** each group's `area.yml` against the region file — it does not
  regenerate it (#44). The region owns `FP_REGION_OWNED` (`fp_region.R`): `name`,
  `watershed_group`, `species`, `min_order`, `schema`, `primary_scenario`, `network_source`,
  `network_guard`, `attribute_by`. The **area** owns everything else, so `subset`, `tile_size`,
  `targets`, a second species' scenario rows, citations, `break_points.csv` and every **comment**
  all survive a region run. Region-owned keys are stripped and re-applied rather than merged, so a
  region file that drops `network_source` actually clears it downstream — a plain merge would leave
  it stale and the group would keep GRABbing when it was meant to BUILD. `flood_scenarios.csv` is
  created when absent and **appended** to when the resolved species has no rows; existing rows are
  never rewritten. In a species region, a group whose species differs from the region's preference
  needs its **own** region file with the same `region:` label — listing it in an existing one would
  point the region-owned keys at the wrong species. (KISP had `skeena_ch.yml` for exactly this; whole
  mode has no species to differ, so it folded into `skeena.yml` under #125.) `targets:` stays
  area-owned, but a whole region **refuses** an area whose `targets` names a non-`all` scenario: it
  would republish a species item, and stac_floodplains_bc v2.0.0 retired those (2026-10-15, stac#76). The publish layer derives its WSG→region roster
  from these files (`region:` + `watershed_groups` only).
  **`DRY=1` writes nothing at all** — it prints the per-group reconciliation it would perform and
  exits. It used to write configs before the dry gate, so the preview was as destructive as a real
  run; that is what #44 was. `scripts/floodplain_lcc/region_config-check.R` asserts all of the
  above with no database (`fp_region_plan` is pure, which is why it can be checked at all). Its
  fixtures are FROZEN copies of the pre-#125 `config/morr` and `config/bulk`
  (`scripts/floodplain_lcc/fixtures/region_config/`): the species rules need a two-species area with
  citations and a `targets` block, and the live configs are whole-network areas now.
- **Per-watercourse attribution (#40):** optional `attribute_by:` in `area.yml` (or the region
  file — carried through like `network_source`) naming a column of the stream network. Step 2 calls
  `flooded::fl_valley_attribute()` (needs flooded ≥ 0.4.0) on the **primary scenario only**, passing
  the scenario row's `max_width`/`cost_threshold` so thresholds match the delineation, and writes
  `<scenario_id>_by_<column>` with the item key plus the grouping column. Absent ⇒ unchanged.
  The delineation is **not** recomputed per group — re-running the VCA on a subset moves the
  boundary (the flood surface interpolates from every seed), so "this river's floodplain" must be
  an attribution of a fixed delineation. **Rows overlap by design** (MORR: 43.6% of the floodplain
  is claimed by more than one watercourse). Measured on MORR at 16.5M cells: attribution costs
  12–14× the delineation, but **85% of that is k-independent** (0.39 s per extra group), so
  `blue_line_key` (k=340, no NA group) is affordable where `gnis_name` (k=33) pools 54% of the area
  into one unnamed group.
- **Item key on every published layer (#30):** `wsg`, `species`, `scenario` — mirroring the STAC item
  id. The same key is a STAC *property* (select items) and a gpkg *column* (separate rows after
  merge), so many areas fetch-and-append into one gpkg and stay separable by attribute; adding an
  area/species never touches a QGIS project. Written at generation time in 02 (scenario delineation
  layers) and 03 (classified + transition). Layer names stay producer-keyed — generic names inside a
  per-area gpkg would collide across species and undo #23's per-layer replace; flattening to generic
  layers is a **downstream merge-time** concern. `scripts/floodplain_lcc/gpkg_backfill-wsg.R <area>`
  migrates pre-existing outputs (idempotent **by value**, so a re-run repairs a wrong value).
- `scripts/floodplain_lcc/fp_disturbance.R` — `fp_disturbance_tag`: config-driven, layer-agnostic
  disturbance attribution (#19). Step 3 tags each transition patch with the overlay layers in the
  shared `config/disturbance.yml` (province-wide DataBC layers loaded into fwapg via `bc2pg`):
  `in_<name>` + carried attrs from the dominant overlapping feature, windowed to `cfg$change_interval`
  (default 2017–2023). Additive — a patch may match several sources (salvage = fire AND harvest); the
  residual (matches none) is the classification-noise floor. Opt-in by file presence (no yml ⇒ step 3
  unchanged, no DB conn). `fire_tag.R <area> [scenario]` re-tags every transition layer of an area
  without the STAC fetch and writes back onto the **main** layer (it used to write a `_disturbance`
  sibling -- #55's orphan class, recreated on every run). It keeps the published geometry, because
  the tagger's `st_make_valid()` rewrites all of it (NECR: 0 of 5,692 invalid, all 5,692 rewritten),
  and it **refuses to write if any cause column would change** (`FORCE=1` overrides), since the
  layer it replaces is published. **Read transition layers with `promote_to_multi = FALSE`:** step 3
  writes a *mix* of POLYGON and MULTIPOLYGON declared `GEOMETRY`, and `st_read()`'s default promotes
  every POLYGON. The first live re-tag did exactly that to necr and bulk (3,947 + 5,024 geometries,
  layer re-declared MULTIPOLYGON) while the check passed, because it read both sides promoted; both
  were restored from byte copies. `disturbance-check.R`'s comparison now reads the schema from the
  gpkg's own tables (`PRAGMA table_info`, `gpkg_geometry_columns`) so no reader default can hide a
  change. **Fire + harvest wired; pest deferred.** Harvest resolves ~30–36% of floodplain tree
  loss previously in the "noise" bucket. **Measured 2026-09-04 on BULK's current output** (the
  2026-09-02 re-run, 1,565.1 ha of tree loss): fire **4.2%** / harvest **30.3%** / no mapped
  cause **65.5%** by area. The 5 / 36 / 62 stated here before was pre-re-run and is dead, not
  superseded. It is now computed at figure-build time into `fig/attribution.png` and stated in no
  prose, which is the only version of this that stays true (#77). The transition
  layer now carries N disturbance attrs → the STAC schema must too (stac_floodplains_bc#6).
  **Context overlays (#95) are tagged by the same code and are NOT causes.** A second list,
  `context:`, holds undated layers that say where a patch is, not why it changed -- today
  `in_wetland` + `waterbody_poly_id` from `fwa_wetlands_poly`. `cfg$disturbance` stays the causes
  and `cfg$context_overlays` the context (never `disturbance_context`: `$` partial-matches, so with
  no sources `cfg$disturbance` would have returned the wetlands and step 3 would have logged them
  as causes -- caught in review before any run).
  `fp_disturbance_validate()` enforces the split at config load: a source must have `year_col`, a
  context entry must not, entry keys are whitelisted (`filtr:` would run a source unfiltered), and
  no carry may land on a patch column -- case-folded, since Postgres and GeoPackage fold case and
  `fwa_wetlands_poly.area_ha` would have overwritten the patch's area. The report refuses a context
  entry and a missing `in_` column (which read as a 0 ha residual). Carried attributes join back
  by **row**, never `patch_id`, which repeats across sub-basins. `disturbance-check.R` asserts all
  of it offline, each rule with a must-fail arm, plus a live section with a snapshot mode it owns.
  **Forward-only, and often "not until forced":** necr and bulk are re-tagged. Any other area gains
  `in_wetland` on its next step 3 run, or from `fire_tag.R` **only where its cause columns would
  not move** -- `mcgr` and `pine` carry no cause columns at all, so `fire_tag.R` refuses them, as it
  refuses any area whose fire or cutblock table has changed since it was tagged; those need step 3
  or `FORCE=1`. `run_region.R` also skips a group whose primary summary exists. `in_wetland` sits on **changed**
  patches only (`changes_only = TRUE`); stable land inside a wetland is the composition table's job
  (#108, below).

  **Lookback overlays (#103) are a third list, `lookback:`, and are not causes either.**
  - **What it is.** An entry is DATED but sits before the change interval. `lookback: 15` derives
    2002–2016 from `cfg$change_interval`; it is never stated as a `window`, which the validator
    refuses. Today the only entry is `fire_prior`, written to the patch as `in_fire_prior` +
    `fire_prior_year` + `fire_prior_number`, and it reaches step 3 as `cfg$lookback_overlays`.
  - **Why it is not a cause.** It reads the same table as `fire`, so its carries are ALIASED
    (`carry: {fire_year: fire_prior_year}`). That map form is new, and `unlist(carry)` still gives
    the patch-side names. In NECR, 2002–2016 fires overlap **27% of unattributed tree loss** and
    more loss than regrowth. So the report states the lookback as a share of the residual and never
    subtracts it, and it refuses a lookback passed as a source. Making it a cause waits for #93's
    labels.
  - **The fire table was loaded `fire_year >= 2017`.** `fire_load-prior.sh` appended the earlier
    years, proving the in-window rows unchanged by md5. The cutblock table is still 2017+.
  - **A lookback is legitimately empty.** 9 of 23 areas have no 2002–2016 fire on their floodplain,
    so the live check reports its count as INFO, and anything downstream must test for the column,
    never for a TRUE (stac_floodplains_bc#6).
  - **Forward-only.** necr and bulk are re-tagged (bulk under #108). `fire_tag.R` may rewrite
    published lookback columns, and it says so when it does.
- **Floodplain composition + the ALR (#108).** `composition_<scen>_<from>_<to>` in
  `floodplain_landcover.gpkg` is a non-spatial table with one row per `(from_code, to_code, status,
  in_floodplain, in_<context>...)`, plus `cells` and `ha`. Every share "of the floodplain" or "of
  its change" is a sum over it. `fp_composition_summary()` is the one definition, which #92 and the
  logs share. `fp_composition.R` holds it; step 3 builds it after its landcover record, and
  `composition_build.R <area> [scenario]` backfills from the rasters on disk.
  - **Report by cell, never by flag.** `in_alr` / `in_wetland` on the patches are any-touch.
    Summed, they overstate change in the ALR by ~5% on NECR and BULK. The cell-centre rule is
    `fp_rast_cells()` (`scripts/fp_raster.R`), which the accuracy module shares.
  - **Two populations.**
    - The classified footprint is the `terra::mask(touches = TRUE)` ring, +5.5% NECR and +6.3% BULK
      over the polygon. It carries `change`, which reconciles one-sided with the transition patches
      (+0.37% / +0.34%, from sub-basin clipping).
    - `in_floodplain` (cell centre in the polygon) is every share's denominator. On it, ALR agrees
      with the vector intersection to 0.05%. On the footprint it was off by 5.4%, which is why the
      column exists.
  - **`status`.** `stable` / `change` / `sieved` / `nodata`. `transition.tif` carries STABLE cells,
    so "non-NA" is not "changed".
  - **Guarded, not merely tied (4 review rounds).** The build refuses BEFORE any write unless all of
    these match the `landcover[<scen>]` record:
    - the classified and transition digests;
    - the `change_interval`;
    - the floodplain, which must not be newer than the landcover run.

    Each was once read "now" from a mutable store and only caught afterwards.
  - **Provenance.** Recorded as a `composition` SIBLING inside `landcover[<scen>]`
    (`fp_prov_set_sibling`). Never top-level: stac_floodplains_bc's reader refuses an unknown
    top-level key, and that would stop every area from publishing.
    - `provenance-check.R` 3c (offline) checks the sibling is well-formed and never stale.
    - `provenance-check.R` 7c (live) checks table ⇔ record, flags orphan spans, and FAILs on a
      record with no composition and no `lulc_summary_<scen>.rds`, which is a step 3 that died in
      its composition.
  - **The ALR is a FROZEN snapshot.** `scripts/fwapg/alr_load.sh` loads it, refuses a reload
    without `REFRESH=1`, and stamps `snapshot=<UTC>; rows=…; record=…` with `COMMENT ON TABLE`. The
    composition copies that stamp into its provenance. A reload moves `in_alr` and every ALR share.
  - **Forward-only:** necr and bulk carry both the table and `in_alr` (backfilled). neexdzii carries
    them from a full step 3, which reproduced parity (770.0 ha, 2,032 patches, the transition
    `outputs_hash` byte-identical to the record before it); it has since been re-baselined on flooded 0.7.0's grid
    (#117: 773.4 ha, 2,018 patches). Every other area gains them on its next step 3. `composition-check.R [area]` asserts it all.
- **The group line: `in_wsg` and `in_open_water` (#53, #138; decided 2026-10-18).** A floodplain
  runs past its watershed group, and the delineation is kept whole: tag, don't cut.
  - **Every vector layer is split along the group polygon** (`fp_wsg.R`), each piece carrying
    `in_wsg`:
    - the scenario layer becomes two rows;
    - `_by_<key>` becomes one row per (key, side);
    - `classified_*` becomes one row per (class, side).

    Under `in_wsg` groups are disjoint, so a regional total is a sum (README's region table, built
    by `fp_fig_region_totals()`). Not `wsg`, which is the item key. The floodplain raster is
    unchanged, so the floodplain `outputs_hash` does not move. The group polygon comes from
    `subbasins.gpkg` when it has exactly fp_wsg_subbasin()'s schema, and from fwapg otherwise
    (neexdzii).
  - **Step 3 no longer clips change patches.** drift's `zones=` intersected last, so the clipped
    patches disagreed with the composition's cells, and composition-check failed on every
    whole-network group (#125). `fp_split_patches()` reproduces drift's intersection exactly and
    keeps the remainder, `name_basin` NA. The inside rows are WKB-identical to the old clipped layer,
    provided the sub-basins go through EPSG:4326 first, as 03 reads them. A row is now a **piece**:
    `transition_patches` counts rows, and the patch key is `(name_basin, patch_id, in_wsg)`
    (`fp_patch_key`, the bridge, bridge-check).
  - **A subset area (neexdzii)** splits a sub-basin piece only where it crosses the line by at least
    1 m2 (`FP_WSG_CROSS_M2`). Its sub-basins reach 3.94 ha past BULK, because they are drawn
    separately from the group polygon. So its pieces with a sub-basin are step 3's own bytes, and
    the parity tree loss is read over them.
  - **Step 3's vector half is `fp_lulc_vectors.R`.** `gpkg_backfill-split.R` calls the same
    functions, and `attribute_tag.R` shares the bridge builder.
  - **Step 3's AOI is `fl_valley_poly()` of the floodplain raster**, which is WKB-identical to the
    pre-split layer. A union of the pieces would move drift's AOI-keyed cache.
  - **`in_open_water`** is a `context:` overlay over `fwa_lakes_poly` + `fwa_manmade_waterbodies_poly`.
    A context entry may list tables, and the query becomes a UNION ALL. It has no size cut-off and a
    single flag, because FWA files a dammed lake as a lake. It is carried as `open_water_poly_id`,
    because wetland already writes `waterbody_poly_id`.
  - **The composition carries both columns, by cell centre.** The group polygon is recorded under
    `inputs.overlays.wsg`, never as a new `inputs` key: `KEYS_COMPOSITION_INPUTS` is closed.
    `composition-check.R` compares in_wsg change cells with in_wsg patches within 0.5 ha (or 0.1%),
    the whole footprint exactly (1e-6), and in_wsg cells with the vector in_wsg pieces within 1%.
    The old one-sided 1% bound is gone; it stays only for layers that predate #53.
  - **Backfill, not re-run.** `gpkg_backfill-split.R <area>` (`DRY=1` previews,
    `BACKUP=<dir>` is required to write, `FORCE=1` overrides a moved cause column only) does all of
    this with no VCA run and no STAC fetch:
    - splits the layers;
    - re-vectorises `transition.tif`;
    - refuses unless the inside rows are the published ones byte for byte (whole-WSG) or by key and
      area (subset);
    - re-tags, then rebuilds the bridge and the composition;
    - moves `outputs.transition_patches` with `fp_prov_set_outputs()`. That edits outputs in place,
      the #126 `fp_prov_restamp` pattern, and leaves `run.datetime_utc` alone, because no raster
      moves.

    It is state-keyed, so a second run is a no-op. **Only the area's own species is touched**: the
    retired species layers stay clipped and untagged until #131 prunes them, and disturbance-check's
    core-columns arm fails on them by design.
  - **Readers of patch totals must filter to `in_wsg`** for an item's own figure. The publish layer's
    handoff is stac_floodplains_bc#98. Measured over all 24 areas:
    `logs/20261018_wsg_split_backfill.md`.
- **IO LULC accuracy (#93): `scripts/landcover_accuracy/` + `reference/<area>/`.** Measures the
  error of the land cover under every number here with a stratified reference sample (Olofsson
  2014). drift owns the sampler and estimators (`dft_accuracy_*`, drift ≥ 0.19.0); this module
  builds the strata, the review project (rfp) and the verdict. `research/landcover_accuracy.md` is
  the topic file. It holds the **pre-registered** classify-ourselves criteria and their operational
  definitions, and both were committed before any result; do not edit them to fit a result.
  `reference/<area>/` holds **committed inputs**:
  - `sample.gpkg`, `strata.csv`, `design.json`: the design record, never hand-edited.
  - `windows.csv`: the measured composite windows, regenerated by `derive`, never hand-edited.
  - `labels.csv`: the labels every accuracy number regenerates from (`labels_b.csv`: the second
    labeller's, used for agreement only).
  - `review_key.csv`: blind `review_id` -> `point_id` and the design (#111). It is append-only, is
    never shipped in the review project, and is never hand-edited. A forced redraw starts a new one:
    the old key maps ids to points that moved (#148).
  - `labels_form.qml`: the review form. Its `imagery` values must equal `FP_ACC_IMAGERY` (checked).
  - `imagery.csv`: which dated orthophoto / air photo epochs cover each point (#103), regenerated by
    `imagery_index-dated.R` after any redraw, never hand-edited. Every sample point is listed (an
    uncovered one with an empty source) and carries the design key, so the build checks it for
    completeness as well as agreement. Orthophoto coverage is read from pixels: a tile's collar is
    zero-filled.
  - `wayback.csv`: per point and endpoint, the Esri Wayback **capture** nearest the endpoint (#115),
    regenerated by `wayback_index-capture.R`, never hand-edited. A release date is not a capture date,
    so it is picked from each release's capture metadata. `wayback_build-chips.R` fetches the chips
    with GDAL into `dated/wayback_<year>/<review_id>.tif`, because QGIS cannot draw Wayback
    (qgis/QGIS#54161). Each chip is clipped to its point's Voronoi cell with nodata, not a mask band:
    a VRT ignores source masks when it composites. Labels decided on them record `esri_dated`, never
    `esri`, which labelling-key rule 5 caps at `low`.
  - **The model labeller (#145).** A blind Plan agent labels every point from contact sheets
    (`review_render-sheets.R`), and a person labels the second-labeller subset, which grew to 75 points
    toward the stable strata. `accuracy_estimate.R` refuses unless the gate pre-registered in
    `research/landcover_accuracy.md` ("Model labeller") holds. `labels_import-model.R` runs
    `prompt` → `extract` → `import` → `freeze` → `publish`.
    - The model's labels stay gitignored behind `labels_model.sha256` until `labels_b.csv` is committed.
    - Every freeze is decided by git history, never by disk. So **merge this work with a merge commit,
      never a squash**.
    - The Read tool re-encodes large PNGs to JPEG, so a label is bound to its sheet by pixels
      (`fp_acc_image_matches`), not bytes.
    - Never read `data/<area>/accuracy/model/` from a session that will label or review blind.
  - **`fly_georef` needs a frame's roll neighbours** for its bearing. Pass the year's full frame set,
    never the fetched sample, and never `suppressWarnings()` around it. fly#88 was this exact
    caller error, filed against fly and withdrawn.

  - **The review is blind (#111).** The working copy carries an opaque `review_id` and no design
    column, because `point_id` encodes the stratum. Change patches and FWA wetlands appear only in
    the `9 After labelling` theme. The labelling key in `research/landcover_accuracy.md` is
    pre-registered, so never edit it to fit labels already made. The export picks `labels.csv` or
    `labels_b.csv` from what the working copy holds.

  Rules that are easy to break:
  - **A `point_id` is not an identity.** drift names points `<stratum>_<k>`, so a redraw moves
    points under the same ids. Every stage checks stratum, cell and map class against the design,
    and `sample_draw-pilot.R` refuses to redraw over labels.
  - **The scenario is the design's, not `area.yml`'s (#140).** `fp_acc_area()` reads it from
    `design.json`'s `transition_layer`, and species and `min_order` from that scenario's
    `flood_scenarios.csv` row. `area.yml` answers only before a first draw. #125 moved NECR to
    `all_ff04` under a `ch_ff04` sample, and every stage followed it; NECR was then redrawn on
    `all_ff04`, the published floodplain (#148). `fp_acc_grid()` refuses a
    transition grid other than the design's. Only `sample_draw-pilot.R` under `FORCE=1` may move the
    scenario. `wetland_composition.csv` and `omission_disturbance.csv` name theirs, and their readers
    compare only the same scenario. So do `windows_clear_obs.csv` and `windows.csv`, read through
    `fp_acc_window_obs_read()` and `fp_acc_windows_read()` (#148).
  - **The population is the classified footprint, not `transition.tif`.** The 1 ha sieve removes
    17% of NECR's IO change (`all_ff04`); it gets its own stratum, whose map claim is "no change".
  - **Wetland is decided per cell** (FWA polygon or Flooded Vegetation), never from the any-touch
    `in_wetland` flag.
  - **Causes come from `design.json`.** So does the lookback: stratum 19, "change in prior fire",
    is drawn at cell level from `fire_prior`. It ranks after the causes, is not a cause (its cells
    stay in unattributed loss), and `accuracy_estimate.R` refuses a config whose lookback differs
    from the design's.
  - **The orthophoto endpoint is private and this repo is public.** It is read from
    the `FP_ORTHO_STAC` environment variable and never written into a committed file. The catalogue's
    collection is discovered, not named. `imagery.csv` carries a year and a resolution, never an
    href or an item id, and the VRTs that do hold hrefs live in the gitignored review project.
  - `accuracy-check.R` asserts all of this offline, with must-fail arms.
  - **Composite windows are measured, not chosen** (`window_count-clear.R`, drift ≥ 0.20.0 clear-day
    counts). The rule was pre-registered before the counts ran, and `derive` writes the committed
    `reference/<area>/windows.csv`, which `chip_build-composite.R` reads. Failed gdalcubes chunk
    reads are invisible to R (drift#87), so every mode runs with `> log 2>&1` and every log that
    filled the count cache is grepped for `repoprted` before `windows.csv` is trusted.
- **Step-2 DEM cache (#122): `fp_dem.R`.** Step 2 and `attribute_tag.R` read the DEM through
  `fp_dem_cached()`, which writes `data/<area>/dem_<sp><order>.tif` plus a `.json` sidecar. NRCan's
  bucket served MRDEM at ~145 KB/s, which made BULK's fetch 37 min of every re-run.
  - **The driver owns the URL** (`FP_DEM_SOURCE`, passed as `source =`; decided 2026-10-13). It is
    recorded as `inputs$dem_source`. `dem_cache-check.R` fails when flooded's default moves away from it.
  - **The key** covers the streams' WKB (row by row), buffer, CRS, source, the object's Last-Modified
    and ETag, the flooded version, and everything `fp_toolchain()` records. That includes sf's PROJ,
    which still picks the read window (flooded#78), and GEOS, whose buffer sets the bbox. Without
    the toolchain, a cache would hide the #117 shift and `run$toolchain` would describe a warp that
    never made the cells.
  - **A hit needs the key and the file's digest.** A tampered file re-fetches. A second HEAD request
    after the fetch refuses to cache if the object changed mid-fetch. The tif is FLT8S, which cannot
    lose whatever terra returns. terra 1.9.50's warp output happens to be float32-exact (measured on
    neexdzii), but that is not a contract.
  - **Fails closed.** The key needs a HEAD request, so a cached run still needs the network. A
    toolchain member `fp_toolchain()` reads as NA stops step 2 rather than hashing "NA".
  - `attribute_tag.R` reads at the buffer step 2 **recorded** (`dem_buffer_m`), not the scenario's
    `max_width`, and stops unless the DEM digests as step 2 recorded.
  - `run$dem_cache` records `FP_DEM_CACHE_RECORD` (hit/miss, the key, the path, Last-Modified, ETag).
    It lives in `run` because Last-Modified can move with the cells unchanged. `provenance-check.R`
    requires it, with `dem_source`, on every entry whose `dem_resolver` is not the pre-#122 string.
    That is a content rule, not a date, so pre-#122 code running later never reads as a defect.
  - 7c reconciles `dem_content_sha256` against the cached file. The same key with a different file
    or sidecar digest FAILs, as does a recorded path the network layer does not imply. Otherwise a
    digest match passes, whatever the sidecar's key. The cache is shared by every scenario of a species and replaced by any other key, so a
    replaced cache is a skip.
- **Whole-FWA floodplain probe (#110, gates #104).** `floodplain_probe-run.sh <area>` delineates one
  scenario from five networks (order ≥ 1, ≥ 2, ≥ 3, bcfp's bypass predicate, the species network) on
  ONE common DEM and times the DEM fetch, the VCA and each attribution separately. Each mode runs in
  its own process for a peak RSS. Helpers are in `fp_whole_fwa.R`, asserted offline by
  `floodplain_probe-check.R`. The arms are R filters over one read, so their nesting is a property
  of the code. The probe writes only gitignored `data/<area>/probe_whole_fwa/` plus committed logs.
  Its anchor replays `fp_floodplain()` into `probe_whole_fwa/step2_replay/` rather than trusting the
  published record, because **the published record does not reproduce on today's toolchain**:
  terra 1.9.50's warp moved the DEM grid ~1.3 m and MORR `co_ff04` came out −0.42% (#117).
  **The cause is PROJ's datum operation, not the GDAL version** (corrected 2026-10-13: the first
  comparison changed GDAL and PROJ together). PROJ 9.5.1 (sf's; its warp lands exactly on the published grid, so the published run used a
  no-shift operation, though its PROJ was never recorded) converts
  NAD83(CSRS)→NAD83 with no shift; PROJ 9.8.1 (terra's) routes through WGS 84, and GDAL's chosen
  grid followed. flooded 0.7.0 pins the grid and the datum step (flooded#67); step 2 refuses
  anything older. `fp_toolchain()` now records terra's GDAL and PROJ (`gdal_terra`, `proj_terra`)
  beside sf's, required on entries written after #117. Every step-2 record from before 0.7.0 is on
  a pre-pin grid; areas are re-run as whole-network under #125. The probe's own figures are on a
  pre-pin grid and were not re-run. Verdict and rule: `research/whole_fwa_floodplain.md`.
- **Habitat join on the blue-line floodplain (#104; `habitat_join-demo.R`).** Join habitat by
  position, never by blue line: by blue line, a polygon takes any habitat anywhere on its blue line
  (MORR: 82% of the floodplain reads as chinook spawning). Each cell takes the nearest segment on a
  blue line that claims it. Shared cells (78.6% on MORR) follow the user's 2026-10-11 decision:
  **areas use the nearest segment among the claiming blue lines** (one owner per cell);
  **"connected to habitat" uses any claimer**. Do not widen "nearest" to every segment: for a
  quarter of cells the nearest one anywhere is an order-1 line the floor left out.
- **Whole-network mode (#104): `species: all`.** Not a fish: the reserved token
  (`FP_SPECIES_WHOLE`, `fp_region.R`) for the whole stream network at order ≥ `min_order` (2, the
  #110 floor) with **no access join**. It sits in the species slot so every species-keyed name
  carries it: `streams_all2`, `all_ff04`, `all_ff04_by_blue_line_key`, `network[all2]`, item key
  species `all`. `stac_floodplains_bc`'s provenance reader used to refuse a scenario key not
  matching `^[a-z]{2}_ff[0-9]{2}$`. stac_floodplains_bc#75 (closed 2026-10-14) replaced that with a
  check that each item finds its scenario, which admits `all_ff04`. Ask `fp_whole_network(cfg)`, never compare the string. 01's read is
  `fp_network_sql()`; its species branch is pinned **byte-identical** to the pre-lift SQL by
  `whole_network-check.R`. The whole branch drops the `streams_access` join, which is not merely a
  filter: groups link never ran its access model on (DUNC) are absent from that table.
  `fp_whole_network_validate()` requires `attribute_by: blue_line_key` (the keyed layer is the
  deliverable) and a `network_source` (a BUILD would drop the schema and run link's access pipeline,
  never exercised in this mode). Step 2 refuses flooded < 0.6.4 (flooded#71).
  - **Habitat is a table, never a column on the floodplain.** Step 1 writes `habitat_link` into
    `aquatic_network.gpkg`: link's per-segment flags for every `<schema>.streams_habitat_<sp>` with
    rows in the group, long form, keyed `(blue_line_key, downstream_route_measure)` plus
    `upstream_route_measure`, every order. It is read **before** any write, so a group with no
    habitat refuses cleanly. Join it on `(id_segment, watershed_group_code)`, never `id_segment`
    alone, which link numbers per group (1.96 M rows for DUNC's 26,827).
  - **Provenance: a `habitat` sibling** inside `network[all<order>]`, the #108 pattern. It records
    `fwapg_sha` from link's log row when there is one (DUNC had none until its 2026-10-15 re-run
    under `fresh_default`), plus `fwa_content_sha256`
    over the group's FWA segments, which a consumer can recompute. `provenance-check.R` refuses a
    habitat block anywhere but a whole-network entry, **and a whole-network entry without one**.
  - **Regions run it with `network: whole` (#125), and a SPECIES region still refuses `all` in both
    directions** (`fp_region_refuse_whole`): listed as a species, the pre-pass would query
    `access_all`; reconciled against an existing whole area, it would turn the area back into a
    species item. A whole region converting a species area in place is the legal direction:
    `config/<wsg>/` becomes the whole-network area, the `all_*` rows are appended to
    `flood_scenarios.csv`, and the species rows and `data/<wsg>/` species outputs stay (decided
    2026-10-13, while the README (#128) and stac staging read them). stac_floodplains_bc v2.0.0
    retired the species items on 2026-10-15; pruning the files left on disk is #131.
    `fp_region_plan` runs `fp_whole_network_validate` itself, so `DRY=1` reports what step 1 would
    refuse.
  - `habitat_join-query.R <area> [species]` is the consumer side. It joins `habitat_link` flags by
    position to the published blue-line layer, taking segment lines from the model's schema, every
    order.
  - **A published floodplain item carries no link output (decided 2026-10-12, #123).** Segments and
    habitat flags differ by link config (`default`, `default_tuned`, `bcfishpass`) and by build, so
    freezing one into an item would tie it to one model. The item's join key is `blue_line_key` plus
    the FWA version; `habitat_link` stays a local snapshot of the build the pilot joined against.
    Publishing segments and flags is link's export (link#308), and the consumer join is to move to
    cutting segment lines from FWA blue lines by route measure. GeoParquet is written with GDAL's
    Parquet driver: `geoarrow` + `arrow::write_parquet()` writes no `geo` key (no CRS), and sf's
    GDAL 3.8.5 has no Parquet driver and is the one that reproduces the DEM grid (#117).
- **Channel migration (#106): rule v2 negative on two groups, not yet validated.**
  `scripts/floodplain_lcc/channel_probe-migration.R <area>` applies a pre-registered rule
  (`research/channel_migration.md`) to IO's Water-involving change. The rule asks whether long,
  thin, channel-adjacent erosion/deposition strips stand apart from flicker and misregistration. On
  NECR and BULK they do not: the strips are less persistent than other wide water change, and
  they do not face each other across the channel. That is a result about the rule on two groups,
  with no labels. Its width filter may discard real slow migration, and IO may map new bars as
  Trees. #106 stays open for labelled review on groups with active channels. **No
  `in_channel_change` tag until then.** `fp_channel.R` holds the helpers, and
  `channel_probe-check.R` asserts them offline. The probe writes only gitignored
  `data/<area>/channel/` plus logs.
- `DESCRIPTION` + `NEWS.md` — the repo is versioned (since 0.1.0, 2026-09-29). The version lives
  in `DESCRIPTION` alone; do not restate it in prose. `/gh-pr-merge` adds the NEWS section, bumps
  the version and tags `v<X.Y.Z>` on merge. `DESCRIPTION` deliberately has no `Imports:`:
  `scripts/packages.R` installs the dependencies, and a second list would drift from it. It also
  must not carry `Type: Project`, which `/gh-pr-merge` reads as a manifest and never tags.
- `data/<area>/` — outputs (gitignored)
- `README.Rmd` → `README.md` + `index.html` (Pages), with `scripts/readme_functions.R` (readers +
  gated figure builders), `scripts/readme_determinism-check.sh` and
  `scripts/readme_content-check.py`. See the two README subsections under `## Working conventions`.
- **Two orthogonal explosions, and the bridge between them (#54):** the floodplain is exploded two
  incompatible ways. `<scenario>_by_<attribute_by>` is one row per watercourse and rows **overlap**
  by design (#40); `transition_<scenario>_<span>` is one row per change patch and rows are
  **disjoint**. Neither answers "how much tree loss belongs to *this* river" alone, and the naive
  spatial join overcounts by up to 94% (MORR attribution rows sum to 795.8 km² over a 411.1 km²
  floodplain). Step 3 writes a non-spatial `patch_watercourse_<scenario>_<span>` table beside the
  patches: one row per (patch, watercourse) pair. **Two fractions, and only one is additive** —
  `overlap_frac` ("what share of this patch does this watercourse cover?", sums to ~2.3 per patch
  because the rows overlap) and `apportion_weight` ("what share is credited to it?", sums to exactly
  1). Weighting by `overlap_frac` overstated MORR tree loss by 83%; `apportion_weight` reconciles to
  431.82 vs 431.87 ha. Three consumer semantics: **inclusive** (every patch touching a river),
  **apportioned** (weight, additive), **exclusive** (`overlap_frac == 1`). Coverage is checked as a
  **union** (`max(overlap_frac)`, 0.966 on MORR) — summing overlap would report ~2.3× and mean
  nothing. `bridge-check.R` asserts it. Absent `attribute_by` ⇒ no bridge **and any existing
  `patch_watercourse_*` layer is removed** — it would otherwise describe a relation the current
  config does not produce (#55's orphan class). That matters because `attribute_by` is
  region-owned: dropping the line from a region file clears it in every group, and the next step-3
  run deletes every group's bridge. Not "step 3 unchanged", which is what this said before #63.
  **The bridge writer had never run on a subset area.** #54's per-tenant-key fix hoisted the patch
  key into a standalone vector *before* the zero-area filter and reused it after, so a single
  sliver pair — 9.9e-5 m², which `round(ov_ha, 4)` sends to `0.0000` ha — left the key one element
  longer than the frame and aborted step 3. It landed one minute after the last neexdzii run, and
  neexdzii is the only multi-sub-basin area, so nothing exercised it until #63. A key that lives
  outside the frame it indexes goes stale the instant that frame is filtered.
- **Legacy layers do not clean themselves up (#55).** #23 made gpkg writes per-layer so a second
  species cannot wipe the first — which means a layer whose *name* goes obsolete is never removed.
  Disturbance attribution used to write `_disturbance` / `_fire` siblings and now writes onto the
  main transition layer, stranding 6 orphans across morr and bulk with matching row counts (BULK's
  were 9,045 each, same as the current layer, which is why they went unnoticed).
  `gpkg_prune-legacy.R <area>` sweeps them: idempotent, `DRY=1` reports, and it removes **only** an
  explicit name pattern — a script that deletes layers it does not recognise is worse than the
  orphans it cleans.
- **Run provenance per area (#33):** every run writes `data/<area>/provenance.json` — what produced
  the outputs, for `stac_floodplains_bc` to publish as STAC item properties (`stac#17`). Three
  sections written by the step that knows the facts, because steps run independently
  (`run_area.R morr 3` is normal) and key differently: `network[<sp><order>]`,
  `floodplain[<scenario>]`, `landcover[<scenario>]`. Each splits into **`inputs`** (a function of
  the inputs, byte-stable across reruns, summarised by `inputs_hash`) and **`run`** (the run event,
  free to vary) — #52's rule applied one level earlier, and the only reason the acceptance
  criterion is checkable at all, since a whole-file comparison could never pass with a timestamp
  in it. `scripts/floodplain_lcc/fp_provenance.R` is the writer (`fp_prov_set` merges one
  section per step, atomically); `provenance-check.R` enforces the split with no database, and
  every one of its 39
  assertions is exercised against input built to break it — including §5b, which constructs the
  DATABASE value shapes offline (`pq__text`, an empty pg array, a quoted comma, timezone
  stability), because no hand-built fixture contains a driver value and that is how a `text[]`
  column reached `main` able to abort step 1 on its first real run.
  **The network section records link's LOG ROW, read wholesale — it does not re-derive anything.**
  link's `config_hash` is a hash over 17 files plus the config name and species list, so a
  self-computed SHA of `config.yaml` would match nothing in `fresh.log` and the two records could
  never be joined. `lnk_log_read()` is a `SELECT *`, so a column the DATABASE has arrives whether
  or not the installed link names it — which is why link#264 is off this issue's critical path,
  and why the row is never destructured into named fields.
  **The landcover fingerprint is a digest of the classified rasters, NOT the STAC item ids.**
  Both #33 and stac#17 originally named drift's `stac_cache_key()`, which hashes the AOI and the
  request parameters and nothing about the response — so an upstream reprocess leaves it
  unchanged, the exact drift the issue exists to catch. Item ids fail the same test and it is not
  obvious: measured live, an io-lulc id is `<tile>-<year>`, the blob path is fixed, and there is
  **no `created` and no `updated` property**, so an in-place re-derivation is byte-identical in
  every id and href. `classified_<yr>.tif` is the landcover as it actually entered the model
  (one changed cell moves the hash), so it measures the output rather than restating the request —
  and it closes the cache-hit hole for free, where the recorded items describe today's query while
  the raster came from a cache written weeks ago. The ids stay, labelled an identity.
  **`nge:landcover_key` should be the raster digest, and IS NOT — it publishes `item_hash` (#64).**
  `stac_floodplains_bc/scripts/fp_provenance.R` maps `landcover_key` to `inputs$item_hash`, a hash
  over the resolved STAC **item ids** — the one field established above as an identity that cannot
  fail when the upstream re-derives in place. The sentence "should be the raster digest" has never
  been true of what ships. Switching it is the publish layer's change, not this repo's; the coupling
  stays one-way.
  **The digest itself was a CONTAINER hash until #64, and is now a CONTENT hash.**
  `fp_raster_content_sha256()` digests cell values plus geometry in fixed 512-row blocks —
  **`block_rows` is part of the contract**, since the digest is over per-block hashes. It replaced
  `digest(file = )`, whose byte-determinism claim holds **within one toolchain and fails across
  two**: measured 2026-09-02 on two machines running the identical commit against the same database,
  28,291,615 cells per year, **zero differing**, identical extent/CRS/resolution/LZW/block
  size/palette — and a different digest, by exactly +10,028 bytes every year. That was TIFF tag
  **42112 (`GDAL_METADATA`)**, 382 bytes under terra 1.9.34 and 5,396 under 1.9.11, the older terra
  carrying the gdalcubes NetCDF attributes into the header. Same GDAL 3.8.5 on both.
  **The tag was the symptom; the cause defeats a naive content hash too.** `terra::readValues()`
  does not promise a storage type, and the trigger is **the PAM `.aux.xml` sidecar**, not the terra
  version — measured on ONE terra (1.9.34) reading the SAME file, changing nothing else:

  ```
  GDAL_PAM_ENABLED unset -> storage.mode "double",  NaN 324891, NA 324891
  GDAL_PAM_ENABLED=NO    -> storage.mode "integer", NaN 0,      NA 324891
  ```

  GDAL writes that sidecar as a side effect of anyone opening the file, so the storage type of a
  raster's values depends on who has looked at it. The two sides of the #63 comparison differed in
  exactly that way — one had a sidecar, the copied one did not — so **the earlier attribution to
  terra 1.9.34 vs 1.9.11 was never isolated and should not be repeated.**
  `v[is.na(v)] <- NA_real_` is the line that collapses `NaN` and `NA_real_`; `as.double()` beside it
  is defensive, and honestly subsumed — assigning a double promotes the vector whatever the index
  selects. **The gap is invisible to every value comparison** — `all.equal()` is TRUE,
  `sum(a != b, na.rm = TRUE)` is 0, NA counts match. Only `identical()` separates them.
  `provenance-check.R` §5c pins container-invariance with two writes under different `metags()`, and
  **§5d pins the normalization itself in pure R** — because §5c reads both fixtures with the same
  terra in one process, so it passes with both lines deleted.
  **`terra`, `sf` and GDAL are now recorded — in `run`, not `inputs`.** They were absent entirely,
  which is why the divergence was undiagnosable from the record. They stay out of `inputs` on
  purpose: a terra version legitimately differs between two machines that agree on every cell, so
  hashing it would reintroduce the churn #64 removes, one field over.
  Two things that could not be recorded, and were recorded as absent rather than guessed: the **DEM
  URL** (`fl_dem_aoi()` builds it in its body, and `terra::sources()` on its cropped-and-projected
  return is `""` in memory or a *random per-process temp path* when terra spills — a
  plausible-looking string that would differ every run; since #122 the driver passes the URL and
  records it as `inputs$dem_source`) and a **package git SHA** where the
  checkout's version does not match the installed one (the link checkout is 0.49.0, installed
  0.47.3, so its HEAD describes code that did not run — a confident wrong SHA is worse than NA).
  `sha_source` names which tier answered so an NA is diagnosable.
  **Forward-only** — an area carries a block once re-run; `run_region.R` treats a missing
  `provenance.json` as cache-invalidating so a resumable region run backfills as it goes, rather
  than the cache freezing the rollout out. Areas and species must run **sequentially**: the writer
  is a read-modify-write over one file and detects a concurrent change by mtime rather than losing
  it silently.
  **VERIFIED LIVE 2026-09-02 (#63)** — neexdzii A/B on m1 plus the same pipeline on m4 reading m1's
  database. `inputs_hash` identical per entry across two passes, `run.datetime_utc` moving, parity
  unmoved at 673.5 km / 142.8 km² / 770.0 ha, and `provenance_ab-compare.R` in-repo so it is
  re-derivable. Evidence: `scripts/floodplain_lcc/logs/20260902_provenance_live-verify_neexdzii.md`.
  Four things the offline half could not have reached:
  **(a)** `lnk_log_read()` returned **30 columns against an installed link naming 26**, unchanged
  across a 0.47.3 → 0.50.0 reinstall — the wholesale-read design demonstrated rather than asserted;
  **(b)** #33 §5 predicted `run_uid` null and it is **populated**, and the issue conflated
  `link_log$link_sha` (written by link at pipeline time, populated) with `fp_pkg_stamp("link")`
  (describes the *installed* package, correctly NA while install and checkout disagreed);
  **(c)** the network `inputs_hash` matched **across two machines** — but see #65, it would have
  matched even if they had read different networks, because `link_log` is a *sibling* of `inputs`
  and so `config_hash`/`run_uid`/`link_sha` are excluded from the hash;
  **(d)** the guard could not gate completeness. Every property was *"every entry PRESENT is
  well-formed"*, so the file left by a run that aborted in step 3 — **4 of 5 entries** — passed, and
  the `-nt` mtime gate passed too because step 2 writes before step 3 runs. `provenance-check.R`
  now derives the expected entry set from the area config and asserts it. **Neither gate is
  sufficient alone; the in-band error count is the only one that caught the abort.**
- **`inputs` answers "same ingredients?", `outputs` answers "same answer?" — and one hash cannot
  do both (#65).** Provenance recorded the recipe and not the cake: two of the three sections
  hashed a *description of the job*. The network's hashed set held the watershed group, the
  species, the schema name and package versions — nothing derived from the network's content, and
  `link_log` is a **sibling** of `inputs`, so even `config_hash` and `run_uid` sat outside the
  hash. The floodplain's was VCA parameters plus `dem_ncell`/`dem_res_m`, which pin the **grid**,
  not the elevations: NRCan re-derives MRDEM at the same footprint and resolution, we cut a
  different floodplain, and not one character moves. So every section now carries `outputs` +
  `outputs_hash` beside `inputs` + `inputs_hash`, and **`outputs` is never folded into
  `inputs_hash`** — "same answer from different data" (the change fell outside our AOI) is worth
  knowing separately from "different answer", which is worth knowing louder.
  **The network's input digest is taken PRE-subset and its output digest POST-subset**, because
  the reach subset is `st_transform` + `st_intersects` — PROJ and GEOS. A post-subset digest in
  `inputs` would make `inputs_hash` a function of the sf build, which is the cross-machine churn
  #64 removed arriving one field over; 01 already sites the freshness guard pre-subset for the
  same reason. **Measured, and it is the cheapest test in the repo:** neexdzii and bulk are both
  `fresh` GRABs on WSG BULK, one subset and one whole group, so neexdzii's *pre*-subset digest
  must equal bulk's whole-WSG digest and its *post*-subset digest must not. Both hold to the byte
  (`37edc39d…` shared, `fa4d47ea…` neexdzii's own), and both reproduce the pre-change artefacts
  exactly.
  **The key is `(blue_line_key, downstream_route_measure)`, NOT `id_segment`** — a deliberate
  departure from #65's own wording. `id_segment` is numbered per watershed group *during
  generation*, so a link rebuild that renumbers would churn the digest on every BUILD and destroy
  the byte-stability the field exists to provide. The composite is FWA-native and is already what
  `cfg$subset` keys on. The value columns are what step 2 **consumes** — `upstream_area_ha` feeds
  the bankfull regression and `map_upstream` the precipitation raster — so a network with the same
  accessible segments and different upstream areas cannot hash the same.
  **`link_config_name` was a hardcoded lie on every GRAB.** 01 asserted the literal `"default"`;
  measured live, neexdzii recorded `default` beside a log row saying `bcfishpass`, and the two
  differ in the natural-barrier set (`bcfishpass` opts in `subsurfaceflow`, the default bundle
  leaves it off). The published provenance therefore claimed the NewGraph methodology for a network
  built under the config this repo explicitly declines to use. It is now resolved from the log row,
  **on the `grab` predicate and not on log presence** — falling back to the build literal "when
  there is no log row" reproduces the defect exactly where it lives, since that is what a GRAB
  source with no log table looks like. `link_config_name_source` names the tier. The `.stamp.md`
  sidecar carried the identical wrong claim and now states the resolved config plus, on a GRAB, an
  explicit note that the config block above describes the **local** bundle.
  **A guard whose two halves are assigned from each other is not a guard.** Asserting
  `inputs$link_config_name == link_log$config_name` cannot disagree once one is derived from the
  other, and whether it fired would depend on statement order. The arm with an external reference
  is *a GRAB may never report `link_config_name_source = "built_literal"`* — it is claiming a
  methodology this machine did not run. The BUILD branch is pinned the other way, by parsing 01's
  own `LNK_BUILD_CONFIG` literal.
  **`sha_source` was free text carrying a `$HOME` path into the hashed half.** Every floodplain
  and landcover entry read `"unresolved (checkout at /Users/…/flooded is 0.6.0, installed is
  0.5.0)"` — machine-local, and #63 measured m1 and m4 disagreeing on that string alone while
  every substantive field matched. It makes the cross-machine criterion **unreadable**: a real
  content difference and a sibling checkout being one release ahead are the same observation. Now
  a closed vocabulary, with the detail sent to the console where naming a path is free.
  **Signed zero moves a digest, and `identical(-0, 0)` is TRUE.** Written as a premise — the
  obvious assumption is that it cannot matter — and the assertion went **red**: `digest()` hashes
  *serialized bytes*, which the two zeros do not share. Unreachable for the Int8 landcover and live
  for the float rasters #65 adds, the floodplain mask being half zeros. `fp_norm_block()` gains a
  third line; `provenance-check.R` §5d pins it with the un-normalized case as the must-fail.
  **`schema_version` was asserted nowhere** and is rewritten on every read, so a bump plus a
  partial re-run labels v1 sections v2 — and the publish layer is downstream of that label. The
  version check alone cannot see it; it is deliberately **paired** with the declared-key check,
  which reports the missing `outputs` block. Neither is sufficient alone.
  **`02` now pins `datatype = "FLT4S"`** on the floodplain write. Unpinned, a terra version
  choosing a different on-disk type moves the nodata sentinel and the digest with zero cells
  changed — #64 with a new cause. Measured byte-identical with and without the argument, so no
  shipped artefact changed. **Vector outputs stay out** (#72): a GeoPackage layer has no
  guaranteed row order and carries floats, so it needs an ordering and precision contract we would
  then have to keep forever. The network's output digest is exempt only because it is taken over
  the same non-geometric key its input digest uses.
  **Forward-only, so the fields do not exist until a step runs again** — `stac_floodplains_bc`
  needs its own change for `schema_version = 2` and the `outputs` sibling, and the coupling stays
  one-way.
- **Byte-deterministic gpkg writes (#45):** GDAL stamps `gpkg_contents.last_change` with wall-clock
  time, so two writes of identical data differ — a rerun was indistinguishable from a change, and
  `file:checksum` downstream would churn every build (GeoPackage is 72% of the published bucket by
  size). `scripts/fp_gpkg.R` pins `OGR_CURRENT_DATE` to a fixed epoch. Pinned via the **environment**,
  not per-call `config_options`: GDAL reads config options from the env, so one call covers all 13
  `st_write` sites plus anything added later, where per-call args go silently incomplete on the 14th.
  Called at **four** entry points — `run_area.R`, `run_region.R`, and the two standalone CLIs
  (`gpkg_backfill-wsg.R`, `fire_tag.R`), which do **not** source `packages.R`.
  `gpkg_determinism-check.R` asserts it (`FP_GPKG_NO_PIN=1` runs the cold path, which must fail).
  **The guarantee is bounded:** a full rebuild into an *absent* file is byte-identical; rewriting one
  layer into an *existing* gpkg is not. `VACUUM` does not close that — it isolates the difference to
  3 SQLite header bytes (change counter, schema cookie, version-valid-for), which are write-history
  counters and cannot be normalized to content, so it was not adopted. Byte equality answers "same
  build?", not "same content?"; the latter needs a content hash over normalized geometry. **"GeoTIFF
  output was measured already deterministic" used to close this bullet and was falsified twice** —
  by #65's `datatype` pin and then by #83; raster container pins live in `scripts/fp_raster.R`.
- **The raster CONTAINER is pinned too, and it is not a function of which terra ran (#83).** Step 3
  writes `classified_<yyyy>.tif` from a SpatRaster drift hands back backed by a gdalcubes NetCDF
  cube (`terra::mask(terra::rast(<year>_<key>.nc), aoi)`). terra **1.9.11** carries that cube's CF
  attributes into TIFF tag 42112 and **1.9.34** does not — measured, 30 tags on all seven years of
  `necr` and `kotl` (m4) and none on `bulk` and `lnth` (m1). Two of the thirty **contradict the file
  they sit on** (`data#type = float64`, `data#_FillValue = nan` on a Byte raster whose nodata is
  255) and `NC_GLOBAL#process_graph` leaks the producing session's `/tmp/Rtmp…` path;
  `stac_floodplains_bc` COGs these with a `CreateCopy`, so they reach the published assets.
  **The #79 split-run had already paid for the isolation** — m4 was levelled to m1 on `drift`, `sf`
  and `gdalcubes`, leaving terra as the only variable — so the discriminator was read out of each
  area's own `provenance.json` rather than measured again. That field exists for this (#64).
  **The divergence is on the READ side.** `terra::rast(<.nc>)` yields zero metags on 1.9.34, while
  `writeRaster` propagates faithfully on both — a dirty raster read and written straight through
  keeps all 30. So on m1 the strip is a **no-op** and no live run here can demonstrate the fix; what
  carries the assurance is `fp_rast_write()` re-reading the file it just wrote and refusing to
  continue, which does not require trusting the strip. Its message names the **toolchain**, never
  `raster_strip-tags.R`: that script repairs a completed run, and a run aborted on its first year
  has written no gpkg layers and no provenance, so repairing and re-running would abort identically.
  **`transition.tif` is clean on both terras, and "it builds a new raster" is NOT why.** `crop()`,
  `mask()` and `deepcopy()` all build new rasters and **preserve** metags — `mask()` is how the tags
  arrive. Value-rewriting ops (`classify`, `app`, `ifel`, arithmetic, `patches`) drop them, and
  `dft_rast_transition()` is one.
  **The guard reads through GDAL, never `terra::metags()`** — terra is the library under suspicion,
  so a guard built on it reports clean exactly where the strip fails. It reads with
  `GDAL_PAM_ENABLED=NO`: GDAL merges a `.aux.xml`'s dataset `<Metadata>` block into the default
  domain, so without that a sidecar written by anyone *opening* the raster in QGIS makes a clean file
  report dirty — and a TIFF rewrite cannot remove a sidecar tag, so the file would be "repaired" and
  report dirty forever. `provenance-check.R` §5f pins all of it with a must-fail arm, and §7 now
  re-derives every `classified_content_sha256` from its raster — the one recorded digest that had
  never been reconciled against its artefact, its year *set* being asserted against `inputs$years`,
  both written by the same run.
  **`raster_strip-tags.R <area>` reconciles what was already written** (idempotent, `DRY=1`), and
  the 14 files in `necr` and `kotl` are done —
  `logs/20260905_raster-tags_strip_necr-kotl.md`. **The band category names are NOT in the TIFF**;
  they live only in the `.aux.xml` PAM sidecar, which is where `stac_floodplains_bc` reads the RAT
  from (stac#34/#35). The first draft of the repair deleted that sidecar as a regenerable statistics
  cache and the class labels went with it, silently, with the content digest agreeing — so the
  script renames both files and asserts `terra::cats()` survived. It permits exactly **one**
  band-section difference, the nodata palette entry `255: 0,0,0,0` → `255: 255,255,255,0` (alpha 0
  both ways, a property of the round-trip), and aborts the file on any other.
  **`gdal_edit.py -unsetmd` was rejected on a measurement that was wrong** and the correction is
  worth more than the verdict: it was reported as destroying the RAT, and it does not — the test had
  copied the `.tif` **without** its sidecar and compared it against an original that had one; all
  256 category rows survive it. It
  stays rejected because it grows the file ~54 kB per invocation and needs `osgeo` bindings nothing
  else here uses. `necr` and `kotl` need a COG rebuild in `stac_floodplains_bc` (stac#68) to pick
  the repair up; the coupling stays one-way.
  **An in-place repair moves the run stamp (#126).** PR #85 left `landcover.<scen>.run.datetime_utc`
  behind the rewritten rasters. That field is published as `nge:produced_datetime`, and stac's
  staging guard refuses a raster newer than it, so necr and kotl could not be staged. The script
  now reconciles after its sweep with `fp_prov_reconcile_late()`:
  - Every late raster must still match its recorded content digest.
  - The stamp moves to the newest one's floored mtime.
  - `run.repairs` records the repair and the stamp it replaced. `run.toolchain` still describes
    step 3.
  - It is keyed on state, because the script is idempotent and a re-run finds nothing to strip.
    So a late file this run did not repair is re-stamped only under `BACKFILL=1`, and only if it
    carries no stray tags. State cannot tell a strip from a `touch`.
  - `fp_prov_restamp()` never goes through `fp_prov_set()`, whose JSON round trip moves
    `inputs_hash` on every live entry. It edits `run` in place, verifies the file on disk, and
    restores the original bytes if anything else moved.
  - `provenance-check.R` 7c now fails a raster newer than its stamp.
  - **`run` can now hold more than one event.** `datetime_utc` is when the bytes were last written.
    The step-3 time is `run.repairs[[1]].previous_datetime_utc` when there are repairs. A reader
    asking "did step 3 re-run?" must read that, not `datetime_utc`. The re-stamp refuses to move
    past a floodplain re-run, because `fp_composition.R`'s ordering guard reads `datetime_utc`.
    Three readers (`provenance_ab-compare.R`'s liveness check and two stac pin checks) read a moved
    stamp as a re-run and skip; they do not pass wrongly.

  necr and kotl are re-stamped (`logs/20261013_provenance_restamp_necr-kotl.md`).
- `scripts/publish_hint.R` — `fp_publish_hint()`: after a run producing publishable outputs (steps 2
  or 3) the runners print the stac release sequence (`run_pipeline.sh` rebuild → `catalogue_release.sh`
  publish; order matters, releasing without rebuilding ships a stale catalogue). `run_region` sets
  `FP_NO_PUBLISH_HINT=1` for its per-WSG children and prints once for the batch (#32).
  **Do NOT wire this repo to call the publish layer.** The coupling is deliberately one-way —
  `stac_floodplains_bc` PULLS from `$FLOODPLAINS_DATA`; floodplains knows nothing about it beyond
  that printed message. Shelling out to the sibling repo would make the dependency circular and
  break the layering (a driver reaching into the publish layer). The hook is advisory by design.

- **Annual LULC series per area (#79):** optional `lulc_annual: true` in `area.yml` makes step 3
  fetch **every** year of `change_interval` (2017–2023) instead of the endpoints plus midpoint.
  Absent ⇒ unchanged. The **transition does not move** — it is measured endpoint-to-endpoint from
  `change_interval`, never from the fetched set — so the flag adds classified years and nothing
  else; verified on all four areas by digest, not by assumption. Area-owned, deliberately: the
  annual areas span three regions, so a region file must never set or clear it
  (`region_config-check.R` asserts it survives a region run). `FP_LULC_ANNUAL` overrides at
  runtime, and is **inherited by `run_region.R`'s children**, so setting it for a region run flips
  every not-yet-cached group with no trace in any `area.yml`.
  **It is a ONE-WAY DOOR per area.** Turning it back off strands four `classified_*` gpkg layers
  and four `.tif`s: writes have been per-layer since #23 and `fp_dir` is never cleaned, so nothing
  removes a layer whose year the config dropped (#55's orphan class, and
  `gpkg_prune-legacy.R`'s transition-only pattern does not sweep it). `provenance-check.R` 7c now
  reconciles the on-disk tif **and** gpkg layer year sets against `inputs$years`, so the revert is
  *detected* rather than merely warned about in a comment — every other check on that field is
  internal, comparing two values the same run wrote.
  **A present-but-empty key is refused.** `lulc_annual:`, `~` and `null` all parse to `NULL`, which
  an `is.null()` guard skips and `isTRUE()` reads as off — an `area.yml` that reads as annual
  running three years, silently. The guard keys on `%in% names(cfg)` for exactly that.
  **Annual is not free, and the fetch is not the cost.** `terra::as.polygons()` runs once per year
  (7× not 3×) and Pass 2 re-crops the whole grid per year; on a whole-WSG area that is the entire
  grid again. Measured 2026-09-05: peak RSS **does not track grid size** — KOTL (203 Mcells of
  bbox) peaked at 54.3 GB and BULK (168) at 20.6 GB, on different hosts. Plausibly terra sizing its
  working set against available RAM; it was **not isolated**, so do not quote either as a per-area
  requirement. 64 GB sufficed for the largest area run on it.

Adding an area = adding `config/<area>/`; no code change. `area.yml` carries `species` (drives
`access_<species>` in 01 — `co`, `ch`, …, or `all` for the whole network, #104), `watershed_group`, `min_order`, `schema`,
`primary_scenario`, and `subset` (blk+drm for a reach, or `null` for the whole WSG), plus the
optional `tile_size`, `attribute_by` and `lulc_annual`.

**Multiple species per area coexist in one `data/<area>/` (#23).** Outputs are keyed by species
(`streams_<sp><min_order>`) and species-prefixed scenario id (`co_ff04`, `ch_ff06`); each run writes
per-layer (`append=file.exists + delete_layer=TRUE`, no whole-file wipe), so a second species lands
alongside the first without destroying it. Run a non-default species via env overrides (no config
edit): `FP_SPECIES=ch FP_PRIMARY_SCENARIO=ch_ff06 Rscript scripts/run_area.R <area>` — the area's
`flood_scenarios.csv` must carry that species' rows (step 2 runs only rows whose `species` matches).
Coexistence is data-layer only (steps 01/02/03).

## Areas

- `neexdzii` — **parity fixture** (coho, BULK subset). The pipeline must reproduce the known-good
  numbers before any new area is trusted.
  **Re-baselined 2026-10-13 (#117)** under flooded 0.7.0's pinned grid — coho-3 network
  **673.5 km**, floodplain `co_ff04` **142.0 km²**, floodplain tree loss **773.4 ha** (2,018
  patches). Two runs reproduced every floodplain and landcover digest byte for byte, and the network
  content digest is unchanged from the 2026-09-02 record. The move from the 09-01 contract spans
  flooded 0.5.0 → 0.7.0, the grid pin among it; evidence `scripts/floodplain_lcc/logs/20261013_flooded070_rebaseline_neexdzii.md`.
  **Re-baselined 2026-09-01** — 673.5 km / 142.8 km² / 770.0 ha, on the grid that moved with
  PROJ. The contract before that (678.2 km / 171.0 km² / 943.13 ha) is
  **dead, not merely superseded**: it was produced by flooded ≤ 0.4.1, whose bankfull regression was
  fed hectares where Hall et al. specify km² and mm where they specify cm/yr — width 8.22× and depth
  3.59× too large on every run the package ever did, so `ff04` was delineating ~14.4× bankfull depth
  against Hall's field-validated 3. Two things moved at once (flooded 0.5.0 **and** the switch to
  link's rebuilt `fresh` network), so the change cannot be attributed to either alone — but the
  network moved 0.7% and the floodplain 16.5%, so the bankfull fix dominates.
  **The retention corroborates independently:** neexdzii keeps **83.5%** of its old `co_ff04`, and
  flooded's own NEWS reports **84.7%** for Parsnip on MRDEM-30 — a different watershed, same DEM,
  within 1.2 points. Record the new numbers as a fresh contract, never as a delta from the old.
- `morr` — Morice watershed group (whole WSG). **Coho + chinook coexist** in `data/morr/` (#23).
  **Remodelled 2026-09-01** (flooded 0.5.0 + `fresh` network): coho `co_ff04` **357.7 km²**
  (87.0% of the old 411.1), tree loss **308.7 ha**; chinook `ch_ff06` **371.6 km²** (85.9% of 432.4),
  tree loss **342.6 ha**. `ch_ff06` and `co_ff06` are **identical** — MORR's coho and chinook
  accessible networks are the same 4,877 segments, so species differs only in which scenario is
  primary.
- `ufra` — Upper Fraser (**chinook** — coho is unmodelled up there; `access_ch` exists). Run:
  floodplain ch_ff04 188.2 km², tree loss 544.5 ha. Burned to the Fraser region's Mergin project.
- `bulk` — whole Bulkley watershed group (coho, `network_source: fresh`, `attribute_by:
  blue_line_key`). **The whole group neexdzii is a subset of**, which makes the pair the cheapest
  standing test in the repo: same WSG, species and min_order, one subset and one not, so a
  provenance field taken *before* the subset must agree across the two areas and one taken *after*
  must not (#65 uses exactly this, and `provenance-check.R` 7c asserts the whole-WSG half of it).
  **Re-run 2026-09-02** under #65: coho-3 network **2205.7 km / 6,858 segments**; floodplain
  `co_ff02` **344.7 km²**, `co_ff04` **386.5 km²**, `co_ff06` **414.6 km²**; 7,161 change patches,
  gross floodplain tree loss **1,565.1 ha** 2017→2023. Published to STAC, which is why it was the
  second area chosen for #65's live verification — the one whose provenance a consumer is most
  likely to be reading. **`lulc_annual: true` since 2026-09-05** (#79): step 3 re-run for the full
  2017–2023 series. The transition did not move — 7,161 patches, `transition_content_sha256` and
  `outputs_hash` byte-identical to the 09-02 record — so every number above still stands. bulk is
  also `readme_functions.R`'s `FIG_AREA`, so its transition layer must keep `in_fire`/`in_harvest`
  or the attribution figure builder **stops**.
- `dunc` — Duncan Lake group (Lardeau River; #120), the **first whole-network area** (#104):
  `species: all`, order ≥ 2, `attribute_by: blue_line_key`. In `columbia.yml` since #125, which moved
  its `network_source` from `fresh` to `fresh_default`. DUNC was in `fresh.streams` and link's habitat
  tables but in neither `fresh.streams_access` nor `fresh.log`, so its first network record carried a
  null `link_log` and `fwapg_sha`. link#328 (closed) added it to `fresh_default`, and the record from
  the 2026-10-15 Columbia run carries that schema's log row (`config_name: default`, `link_sha`
  present).
  First run 2026-10-12 on flooded 0.6.5's pre-pin grid: `all_ff04` 185.0 km², 1,942 blue lines with
  floodplain, step 2 in 8.9 min. Log: `scripts/floodplain_lcc/logs/20261012_whole_network_dunc.md`.
  The 2026-10-15 re-run on the pinned grid (`fp_region_cache_stale` forced it) gives **185.2 km²**,
  1,948 blue lines, 1,299 change patches and 116.9 ha of gross tree loss.
  `composition-check.R dunc` failed its old 1% change-vs-patch bound at +4.70%: change cells inside
  the group polygon equal the patch total (#53). Since #53's split (2026-10-18) the bound compares
  in_wsg cells with in_wsg patches, and DUNC passes at -0.03 ha. Its patch layer is 1,446 pieces:
  the 1,299 patches plus 147 outside the group. A forward step 3 reproduced the backfill byte for byte. Log: `scripts/floodplain_lcc/logs/20261017_whole_network_columbia.md`.

Whole-WSG areas use the **FWA group polygon** as the single sub-basin (`fp_wsg_subbasin`; no
`break_points.csv` needed). The earlier single-outlet break point does NOT generalize — delineating
upstream of the mainstem outlet over-shoots a tributary group 2–40× (only headwater groups like
MORR/UFRA happened to work). Interior sub-basin delineation is deferred. Pick species by which
`access_<species>` column the fwapg schema populates — the region pre-pass does this automatically.
A whole-network area (`species: all`) needs no access column at all.

**Every region file is `network: whole` since #125**, so the species figures below describe
items stac_floodplains_bc v2.0.0 retired on 2026-10-15, when it published every group's `all_ff04`. Whole-network
km at order ≥ 2 equal `fresh.streams_vw_bcfp` to the km in all 23 region groups in their region's
schema (measured 2026-10-13), and every group has `streams_habitat_<sp>` rows there. That includes
**MCGR (2,833 km in `fresh.streams`) and PINE (5,768 km)**, the two groups #76 blocked on their
species networks: neither block applies to the whole network, and both ran in that mode on 2026-10-15.

**Skeena ran whole-network 2026-10-14** (`run_region.R skeena`, flooded 0.7.0), and is the first
region in that mode. `all_ff04` came out at BULK **660.0 km²**, MORR **479.3**, KISP **324.4**.
Gross tree loss 2017→2023 was 2,793.4 / 659.5 / 350.5 ha. Wall time was 59.0 / 15.7 / 24.0 min,
with about 16.5 GiB peak. `composition-check.R` failed its old 1% change-vs-patch bound in all three
(+1.47 / +4.40 / +1.27%). That is the #53 edge effect: change cells inside the group polygon equal
the patch totals exactly. Since #53's split (2026-10-18), all three pass. The species layers stay beside these and fail `disturbance-check.R`'s
context-column arms, which are forward-only. Log: `scripts/floodplain_lcc/logs/20261014_whole_network_skeena.md`.

**Fraser region** (chinook until #125): LCHL, LSAL, WILL, TABR, UFRA, NECR, MORK, FRAN,
BOWR, MCGR plus THOM, LNTH, UNTH (the Thompson groups, added 2026-09-03) — **13 groups**.
`ch_ff04` totals **3,127 km²** across the 12 that have been re-run on `flooded` >= 0.5.0.
The former figure (3,366 km² over 10 groups) is **dead, not merely superseded** — it was produced
under the bankfull units defect, same class as the neexdzii contract in `README.md`. The gross
tree-loss figure that sat beside it (15,022 ha) is pre-correction too and is **not restated here
because it has not been recomputed**; recompute before quoting it. MCGR is excluded from the
3,127: it is still on its 2026-07-12 pre-0.5.0 output (290 km², over-mapped), and its species network
cannot be re-run (#76).
**Fraser ran whole-network 2026-10-15** (`run_region.R fraser`, about 5 h): all 13 groups have
`all_ff04`, MCGR among them at 355.3 km² (#76 does not block whole mode). Do not sum the groups:
neighbouring floodplains overlap (#53).

**Peace and Columbia ran whole-network 2026-10-15** (chained, flooded 0.7.0), every group `ok`.
`all_ff04`: PCEA 843.3 km², PARS 559.4, PINE 488.9 (PINE's #76 block does not apply in whole mode);
KOTL 754.1, LARL 375.5, SLOC 154.5, DUNC 185.2 (DUNC's re-run on the pinned grid).

**#125's acceptance ran on all four regions 2026-10-17**, read-only on the runs' outputs. That was
after stac_floodplains_bc v2.0.0 had published them (2026-10-15), so it checked live items and gated
no release. Logs:
`scripts/floodplain_lcc/logs/20261017_whole_network_{fraser,peace,columbia}.md`, beside Skeena's.
`region_checks-run.sh <region>` runs the per-group checks, and `region_acceptance-report.R <region>|all`
derives every table in those logs from disk. Both reproduced the Skeena log before being trusted,
except BULK's outside-polygon area: 1,317.5 ha by cell centre, against a hand-derived 1,318.2.
- `provenance-check.R` passes in all 23 groups, as does the `all_ff04` section of `disturbance-check.R`.
  Inside-polygon change cells equal the patch totals within 0.12 ha everywhere, and classified
  coverage of the floodplain is 0.9991–1.0001.
- Expected failures: `composition-check.R`'s 1% bound, breached in every group (replaced under #53,
  after which all 23 pass; `logs/20261018_wsg_split_backfill.md`), and the species layers'
  context columns. The breach is +1.1% to +7.8% in the other 22 groups, which is the #53 edge. In PCEA
  it is +225%, from the reservoir spill below.
- Two kinds of FAIL are new, each with its own issue:
  - NECR's composition check (5): the #93 accuracy module still resolves `area.yml`'s scenario, but
    its design is on `ch_ff04` (#140; fixed there, and the design moved to `all_ff04` under #148).
  - `bridge-check.R`'s unweighted union proxy on PCEA, LARL and SLOC. The true union is 0.94–0.96
    (#139).
- The outlier screen flagged **PCEA**: 41.7% of its floodplain lies outside its polygon, and 83.6%
  is reservoir or large lake (Williston). Waterbody polygons enter the floodplain unclipped
  (#138): FWA holds Williston in `fwa_lakes_poly` as one polygon per group (PCEA, PARA, FINA)
  sharing one `waterbody_key`, and step 1 selects lake and wetland polygons by key with no group
  filter, so PCEA takes all three. FWA files a dammed lake as a lake, which is why #138 flags
  `in_open_water` rather than reservoirs. The retired `bt_ff04` was worse.
- The order-2 headwater look over imagery is #141.
- `habitat_join-query.R` ran on the 20 Fraser, Peace and Columbia groups (2026-10-18, flooded 0.8.2): every floodplain cell is
  attributed everywhere, and every habitat row matches in Fraser, Peace and DUNC. KOTL, LARL and SLOC
  have 21 / 35 / 10 unmatched rows per species, because link 0.66.0 rebuilt `fresh_default` on 2026-10-17,
  after step 1 wrote `habitat_link` (KOTL, LARL and SLOC from the 2026-08-27 build). **The query joins a step-1 snapshot to the live schema's lines**, so
  any rebuild of the schema shows up as unmatched rows. #123 plans cutting the lines from FWA by route measure instead.

**Columbia region** (`columbia.yml`, **bull trout** until #125; DUNC joined then): KOTL 707.8 km², LARL 306.9, SLOC 129.6 at
`bt_ff04`. ch/co/st/salmon are unmodelled here — verified empirically (`access_* = -9`, the "not
modelled" SENTINEL, not NULL) rather than inferred from the barrier history (Grand Coulee / Chief
Joseph 1942; Bonnington Falls). Two traps this region exposed under species mode. Both still hold
for any species region; whole mode removes the second, because order ≥ 2 km with no access predicate
agree with bcfp to the km, so `columbia.yml` dropped `network_guard: warn` under #125:

- **`species:` is an ordered preference resolved FIRST-modelled, not BEST-modelled.** `access_bt`
  > 0 in all three groups, so `bt` always wins and the listed `wct` never fires — even in KOTL
  where wct has the longer accessible network (2,037 vs 1,920 km). To model wct too, add a SECOND
  region file with the same `region:` label, not a second entry.
- **The GRAB freshness guard fires on config difference, not just staleness** (#37). Columbia GRABs
  from `fresh_default` (link ≥ 0.45.0) and needs `network_guard: warn`: it diverges +1.8/+2.5/+6.6%
  from the bcfp reference, but across all 49 groups in both schemas the `default` bundle runs a
  median **+0.7%** over bcfp (IQR +0.1–2.6%) because `default` leaves `subsurfaceflow` OFF as a
  natural barrier where `bcfishpass` opts it in. The 2% default tolerance is tighter than the real
  spread, so ~a quarter of groups trip it against a perfectly fresh source.

`run_region.R` carries `network_source` / `network_guard` from the region file into each group's
`area.yml` on every invocation, so hand-editing them **there** is overwritten on the next region run
(they are region-owned — see the ownership rule above), and the `FP_NETWORK_*` env overrides leave
the choice unreproducible. Set them in the region file.

## Prerequisites (when running)

Local `fwapg` (libpq env vars); `link` ≥ 0.44.0, `flooded` ≥ 0.7.0 (#117), `drift` ≥ 0.10.0, `fresh`, `terra`
≥ 1.9-25 (flooded 0.7.0's floor); internet for the national MRDEM-30 (`flooded::fl_dem_aoi()`; a cached DEM still makes one HEAD request, #122) and Microsoft Planetary
Computer STAC. **`drift` ≥ 0.10.0 is a CORRECTNESS floor, not a feature one** — 0.6.0 was merely
where `dft_stac_fetch` gained `tile_size`, but before **0.10.0** the fetch issued a single
`get_request()` with no paging, so an AOI whose item set spans more than one page was built from a
partial collection: a wrong raster, silently, with `item_ids_complete` structurally unable to
report it (#81). `fp_lulc` asserts the floor.

## Running gotchas (learned the hard way, issue #1)

- **Two drift scaling bugs, both now FIXED — keep the verify-coverage habit.** `dft_stac_fetch`
  used to key its cache on source+year only (no AOI), so a second area silently reused the first
  area's rasters (drift#25, fixed in drift 0.2.3 — cache key now hashes the AOI). And
  `dft_transition_vectors` used to process the full raster grid per transition class and OOM on
  wide-bbox floodplains (drift#27, fixed in drift 0.2.4 — single `terra::patches()` pass, hence the
  terra ≥ 1.8-10 floor). And large-floodplain LULC exhausted memory in the transition (drift#34,
  fixed in drift 0.4.0 — streaming `dft_rast_transition` + `changes_only`, which `fp_lulc` passes).
  The class of failure was "scales on small AOIs, breaks on large ones" — so still **verify LULC by
  checking classified coverage ≈ floodplain area** before trusting numbers when scaling to new groups.
- **Wrap long runs in `caffeinate -s`.** The big-floodplain STAC fetch is ~30 min and download-bound
  by default (it downloads the whole floodplain *bounding box* — ~10× the floodplain). drift 0.6.0
  ships `dft_stac_fetch(tile_size=)` (drift#36), exposed as an **opt-in per-area `tile_size:` in
  `area.yml`** (absent ⇒ unchanged bbox path). **It was benchmarked under #8 and REJECTED — do not
  reach for it to speed up a slow fetch.** Tiling is *slower* at every tile size on every AOI tested:
  neexdzii full step-3 **6.3× slower** (66 min vs 10.5), FRAN direct fetch 0.79× at 20 km and 0.31×
  at 10 km. The reason is geometric and robust — a floodplain is a thin diagonal corridor, the worst
  case for square tiling: coarse tiles blanket the bbox with no download saving but N× per-tile
  overhead, fine tiles hug the corridor but explode round-trips. Accuracy was never the issue
  (≥ 99.999% agreement, no seam band). The knob stays wired but **off**; the bbox waste has to be
  fixed **in-cube** (drift#36 `filter_geom`), still blocked by gdalcubes#110 (OPEN — segfault on
  compute, 0.7.4 macOS arm64). Verdict: `research/20260711_lulc_tile-fetch-benchmark.md`. Long
  background jobs get killed by macOS idle sleep — `caffeinate -s Rscript scripts/run_region.R
  <region>` (the resumable runner picks up any interrupted group).

## Working conventions

### The database is a Docker container — check the right transport before declaring it down

`fwapg` runs as a **Docker container** (postgis), published on a TCP port. Two ways to
conclude wrongly that it is down, both hit on 2026-09-01:

- **`pg_isready` with no `-h` tests the unix socket** at `/tmp`, which a containerised server does
  not create. It answers `/tmp:5432 - no response` while `pg_isready -h localhost` answers
  `accepting connections`.
- **The `PG*` variables are set in R's environment file,** which R reads and **bash does not**. So a `psql`
  probe from an agent shell has no host, port, or database and falls back to the same socket —
  while the R pipeline, three lines away, connects fine.

Both failures are about the probe, not the server, and both look identical to a real outage. Check
`docker ps` and `pg_isready -h localhost` before concluding anything; to use `psql` from bash,
export the same `PG*` values in the shell first:

```bash
export PGHOST=<host> PGPORT=<port> PGDATABASE=<db> PGUSER=<user> PGPASSWORD=<password>
```

The cost of getting this wrong is not just a wasted check. It sent a genuine step-1 bug — a
`text[]` column aborting the provenance write — into `main`, because the one code path that would
have caught it was believed to be unreachable.

### A verification that genuinely cannot run becomes its own issue — the parent still closes

When a check truly cannot be run (an in-flight `link` rebuild writing to the schema this repo
GRABs from, a machine without the container), file it as its own issue carrying the exact
commands, the gating, and the specific questions it should answer — then let the parent issue
close and name the follow-up in the PR body and the merge report.

**Why:** the two alternatives are both worse. Holding the parent open misrepresents finished
design as unfinished and blocks whatever depends on it — #33 gates
`stac_floodplains_bc#17`. Merging silently is worse still, because a closed issue reads as
verified. #63 is the worked example — and also the cautionary one: it was filed on a false
premise, so **establish that the check is really blocked before filing**, or the issue documents
your diagnostic error as a project constraint.

**How to apply:** do everything that *is* offline-verifiable first and say what it covered — #33
shipped a guard with every assertion exercised against input built to break it, plus a live-STAC
A/B, with no database at all — so the gap was narrow
and nameable rather than "untested". Gate any run on the **in-band error count and the output
mtime**, never on the wrapper's exit code: a run that crashed before writing makes an A/B compare
a stale file against itself and pass.

### The two READMEs are complementary, and the boundary is a rule (#77)

**Each repo states only what it owns, and neither restates the other's numbers.** `floodplains`
owns the model — VCA, flood factors, what "accessible" means, the uncertainties, how to re-run,
provenance. [`stac_floodplains_bc`](https://github.com/NewGraphEnvironment/stac_floodplains_bc)
owns the catalogue — the item model, how to get the data, counts, extent, version, and the
licence and attribution of the published products. The same rule is written into that repo's
`CLAUDE.md`, and it cuts both ways: its safety summary restates this repo's attribution
percentages, which #77 leaves open.

**Why:** `floodplains` said "20 items live" while the collection served 23, and listed 10 Fraser
groups where `config/regions/fraser.yml` listed 13. Neither was a typo — both were true when
typed, and nothing regenerated them. A number copied across the boundary has no mechanism keeping
it honest, so the failure mode is **recurrence**, not the current wording.

**How to apply:** every fact this README states is either regenerated from committed config at
render time (`fp_readme_roster()` reads `config/regions/*.yml`, `fp_readme_scenarios()` reads
`config/<area>/flood_scenarios.csv`) or it is a link. `scripts/readme_content-check.py` greps
both rendered targets for an item count, a collection extent and a collection version, so a
restatement fails a check rather than waiting to be noticed.

### The README is generated, and both of its targets are committed artifacts

`README.Rmd` renders `README.md` (github_document) **and** `index.html` (html_document,
`self_contained`), which GitHub Pages serves at
<https://www.newgraphenvironment.com/floodplains/> from `main` at `/`. `.nojekyll` is committed
so Pages serves the file rather than running Jekyll over the tracked `.md` files under
`planning/`, which outnumber everything else in the repo; there is no `CNAME` — the org user site owns the domain and every project page
inherits it.

**The site is served from the repo ROOT, so every tracked file is a public URL.** Verified
2026-09-05: `/floodplains/CLAUDE.md`, `/floodplains/planning/README.md` and
`/floodplains/research/README.md` all return 200 under the org domain. The repo was already public
on GitHub, so nothing became secret-exposed — what changed is the *discoverability profile*: these
are indexable paths on `newgraphenvironment.com` now, not files behind a GitHub UI. Treat anything
committed here as published. Machine-local memory stays the home for infrastructure identifiers,
run state, and anything about a person's plans.

Two params, both defaulting **FALSE** and for different reasons. `rmd_on` switches the targets,
and `README.md` is the artifact an accidental Knit would destroy. `update_figs` gates the figure
builders, which read the gitignored `data/bulk/` — so a routine render needs no data, no database
and no network, and `fp_fig_require()` **stops** rather than emitting a page with holes when a
committed PNG is missing.

**Never plot inline.** Figures are written to `fig/` by a gated builder and pulled in with
`knitr::include_graphics()`. A plotting chunk lands the `.md`'s image in `README_files/`, which is
gitignored, so the page renders on the author's machine and shows a broken image everywhere else —
and both rendered files still hash identically, which is why
`scripts/readme_determinism-check.sh` checks for that directory **by name** rather than through
`git status`. Measured: the porcelain form reported OK with `README_files/` sitting on disk.

**`fig/attribution.png` has a second, committed copy.** The company site's Open Source page
shows it from its own file (`newgraphenvironment.github.io`,
`content/project/open_source_software/floodplains_attribution.png`). A rebuild here is not live
there until that copy is swapped, and the site's copy rules apply to the figure's text: plain,
present tense, no "not yet" (#136).

## Conventions

Run `/claude-md-init` to sync New Graph soul conventions below the marker.

<!-- BEGIN SOUL CONVENTIONS — DO NOT EDIT BELOW THIS LINE -->


# Agent Operating Rules

How an agent session works here: clocks and waiting, subagents, evidence, and when to come
back to the user. Worked commands and background, under the same headings, are in
soul's `conventions/reference/agent-operations.md`, which no `CLAUDE.md` loads.

Citations sit in `<!-- evidence -->` blocks, which a repo's `CLAUDE.md` omits; the full text
is in `conventions/agent-operations.md`. A new citation goes in its rule's block, and the
remedy stays in the rule (`code-check.md`'s header; `/compact-prep` step 5).

## 1. You Have No Clock Between Tool Calls

**Every duration claim comes from `date`, never from how much waiting felt like
it happened.**

Background `sleep` returns at once, and a count of polls is not elapsed time: two tool calls
15 seconds apart by the clock can feel like ten minutes of waiting.

**How to apply:** before saying *any* duration — "still running after N
minutes", "this has been X a while", "longer than usual" — run `date -u` and
subtract a real start time. `gh run list --json createdAt` gives it for CI. If a
claim about slowness would change what the user does next, it needs a measured
number or it does not get made.

The same rule covers process state: `ps` and task-status listings have both been observed
wrong. Check the artifact (an output file's size, its mtime, the service's own API), not the
wrapper, and the file, not a link to it (`ls -lL`; §2, "Don't trust status").

**Measure in UTC; report clock times to the user in Vancouver time, and write those words.**
An ETA or a "finished at" for the user reads `9:22 AM Vancouver time`, not `16:22Z`, and never
the tz abbreviation, which prints `MST` since BC dropped the clock change; add UTC only when the
exact instant matters. Convert with a tool, never by hand, on a host whose tz database knows BC's
change (`TZ=America/Vancouver date +%z` reads `-0700` in winter; `-0800` means a stale one):
`TZ=America/Vancouver date '+%-I:%M %p Vancouver time'`, or the converter in the reference file for a given instant; keep
an input's trailing `Z`, because a time with no offset is read as machine-local. Durations need
no zone. Stored artifacts stay in UTC: commits, logs, filenames, `research/`, PR and issue bodies.

*16 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### The same blind spot picks the wrong waiting tool

Not having a clock also makes a **chain of background sleeps** feel like
waiting when it is not. Pick the instrument by how many answers you need:

| you need | use |
|---|---|
| one notification when a condition becomes true | `Bash(run_in_background)` with an `until` loop that exits, its probe local or the whole loop on the remote host |
| one per state change, ending on its own | `Monitor` with a command that emits and then exits |
| a value you must have before the next step | a **foreground** call, so the blocking is explicit |
| a long job that notifies when it exits | `Bash(run_in_background)` with the command as plain foreground text: no `&`, no `nohup` |

A repeated `sleep N; grep` suits none of them. **Every background loop has a deadline**
(`timeout 6h …`, or a count), never a `pgrep -f` gate. **Tell: if you are about to spawn a
second waiter for the same thing, the first was the wrong shape.**

**An `until` waiter over `ssh` to a Mac exits 0 whatever the remote command did:** gate on
what it prints (`code-check-shell.md`, "Over Tailscale SSH to a Mac, `ssh` exits 0").

**And a waiter's notification is a wrapper's exit too.** Re-read the condition and the job's
own state in a foreground call before reporting it done, against a marker only this run's end
can produce: clear it at launch, or check it is newer than a stamp touched at launch
(`code-check.md`, "A wrapper's exit is not the work"), never a string grepped out of a log.

A `Monitor` filter must match failure states too: silence reads as "still running".

**Never end a backgrounded call's command with a trailing `&`.** Nothing in it waits on the
job, so the call's wrapper exits at once and notifies **exit 0** whatever the job then does. Pick one mechanism from the table, never two.

*22 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Don't edit files a long-running suite is still reading

`devtools::test()` and its equivalents load each test file **when they reach it**, so edits
made mid-run are half-applied and the result describes a tree that never existed. **The tell
is a moving denominator:** 3490 passes, then 3496, then 3500, on "the same" tree.
`Rscript file.R` parses incrementally too, and there the tell is a **syntax error quoting a
line that does not exist**.

Before a long run, commit. While it runs, touch nothing it reads: do issue bodies, PR text,
reading, planning. If an edit cannot wait, kill the run rather than keep a result that has to be re-litigated. When a long run fails, get the `file:line` before forming any theory: a
mid-flight edit and a real regression look identical in a summary line. **A commit is an edit too** where a pre-commit hook stashes unstaged files: stage what the run reads, or hold the commit.

*10 lines of evidence for this rule are in `conventions/agent-operations.md`.*

## 2. Subagents Are Evidence, Not Dependencies

**Spawn on your own judgment. Don't block on one. Don't trust its status. Verify its claims in both directions.**

### Spawning is your call, not the user's

Deciding to spawn a subagent is an engineering judgment, the same kind as choosing
to write a test or run a grep. **Do not ask permission for it.** Under **Always Away** the work
stalls until the user wakes up, for an answer that was yours to make.

This does not soften `karpathy.md` §1's asks — *"if uncertain, ask"*. Those are about
**what the user wants**: intent, scope, an ambiguous requirement, a tradeoff only they can
weigh. Ask about intent; decide about mechanism.

#### Standing authorization: the harness bars the Agent tool by default on Opus 5

Opus 5 sessions carry a hardcoded CLI instruction, *"Do not call the AgentTool unless the
user requested it"*, which no local setting reaches. **The clause is conditional, so this
convention is the request:** invoking a skill that mandates subagents (`/code-check`'s
rounds, the Plan review in `planning.md`) **is** the user requesting them. Spawn them. This
is a standing user instruction (the owner, 2026-08-29), for the mandated spawns only: the
bounds below hold, and a workflow or deep-research fan-out still needs an explicit ask.

**Spawn without asking** when a skill or convention mandates it, when you want fresh eyes on
your own work, when a sweep will **locate** what matters faster than reading serially (then
read directly whatever you will act on), or when independent items can run concurrently.
**Do it yourself** when one grep answers it, or when the work depends on conversation context
a subagent will not have. If you would sit idle waiting, spawn and keep working, or do it
inline.

**Bounds you enforce yourself, rather than converting into questions:**

- **Two or three concurrent is the working default, and about five per task.** Bound both.
  Past that total, **say so in your next message.**
- **Do not let a subagent fan out again.** `Explore` and `Plan` cannot spawn;
  `general-purpose` can, so put "do not spawn subagents" in its prompt.
- Unnamed, delivering by file — `planning.md` carries the mechanics.
- **Report after, not before.** Say what you spawned, and relay what it found — a subagent's
  report never reaches the user on its own.

*10 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Don't block

Spawn a background subagent, then keep working on the lowest-risk part of the task
(scaffolding, data files, tests). Treat findings as a review of landed work, not a
precondition. If a result must precede the next step, run it synchronously
(`run_in_background: false`) so the blocking is explicit.

*8 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### When your own queue is empty, wait; a new move starts elsewhere

With nothing of the task left while a review or a long run is in flight, wait or finish without
asking, and name the free moves (`planning/backlog.md`, `umbrella.sh next`) in the report. A
waiting session starts none.

*7 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Don't trust status

**Never report an agent as stalled, or as still working, on status alone.** A subagent's
`tasks/<id>.output` is a symlink that `ls -l` reports as frozen; `ls -lL` follows it.
Never read the transcript itself, it overflows the context; even a growing one shows activity,
not that a report will arrive. Decide nothing on it; wait for the event, against a clock:

- **Note the spawn time with `date -u`** (§1) and wait for the completion notification, not a
  file waiter. Until it arrives, the report is "spawned at T, no notification yet", never
  "stalled". Keep working, outside the diff.
- **Deadline:** 60 minutes from the spawn for a `/code-check` round; none for a background
  Plan review, checked against `date -u` at each wake.
- A replacement gets its own findings path, and is a spawn, so it counts toward the bound. The
  original may still deliver: read whichever arrives, both if both do.

**Never record a review as "Clean" on an idle notification.** The reviewer **writes its
findings to a file and reports only the path**; a missing or empty file after the
notification or the deadline means the round is re-run. Spawn reviewers unnamed: a named
spawn idles instead of completing.

*20 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Verify claims, in both directions

Subagent output is evidence, not verdict: acting on a wrong finding and dismissing a late
review wholesale both happen. **Cheap probe first, then act.** Reproduce the claim before you fix it
and before you dismiss it: a finding you cannot reproduce is one you do not yet understand.
Probe a quoted source by reading the passage around the quote, not by finding it.

*6 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Fan out inside one process

A workflow that shells out **once per item** costs one permission prompt per item; **inside
one process** it costs one. An unattended run that stops for approval on item 3 of 200 has
gone idle, and the wrapper reports nothing.

- **Prefer one process doing N items over N processes doing one.** Loop inside the
  language runtime; shell out once, for the batch.
- Where a per-item subprocess is genuinely required, allowlist its command **before**
  the run.
- If a run keeps stopping for approval, look at whether the loop sits inside or outside
  the process boundary before adding allowlist entries.

*5 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### A subagent that must not know the answer must be a Plan or Explore type

A `general-purpose` subagent carries the project's `CLAUDE.md`; `Plan` and `Explore` do not.
So a blind reader, a blind reviewer or any control that must not see prior results is spawned
as `Plan` or `Explore`. Check it rather than trusting the brief: a canary of each type, given
no tools and asked whether its context mentions the term, settles it in seconds. Neither
type can write, so take its output from the transcript by script, not by retyping, and audit
the transcript's tool calls for reads outside what it was given.

*4 lines of evidence for this rule are in `conventions/agent-operations.md`.*

---

## 3. Evidence, Not Impressions

**Measure before you characterise. Presence is not provenance. "Unknowable" is a
claim.**

### Measure before you characterise

When a decision turns on **what something contains**, open it and count. Do not
describe it from its structure, from an issue's claim about it, or from a tag list.
A heading tells you a thing is *present*, never that it is *populated*.

**A measurement carries the time it was taken.** One made earlier in the same session is not
a current one, least of all for anything another session can change underneath it. For
anything git-backed, `git fetch` first: reading a local clone and reporting it as the state of the world is the same error
with a longer fuse. **And before hand-rolling a parser for a probe, check whether the code
already has one**: a bespoke parser silently narrows the population it can see.

**It also carries the artifact it was taken from, so two measurements that contradict are
usually two artifacts rather than one wrong number.** A schema and a migrated database, a
changelog and the code, a freshly built table and the persisted one it writes into: each
answers differently, and a rule written from one is wrong about the other. Name the artifact
each was taken from, and which one the claim is about, before calling either wrong.

**A host that times out from one machine is not blocked until the local link is ruled out**:
ping the gateway, try a second machine.

*23 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### A share is not robust to an unresolved definition until you measure the spread

When a result is expressed as a share, a ratio or a ranking and called "unaffected by
whichever definition proves correct", **compute the statistic under each candidate
definition and report the spread beside it.** If the spread is material against the claim
being made, the definition is a blocker, so schedule it first. A share is invariant to a
filter only when the filter is uncorrelated with the thing being measured.

*20 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Presence is not provenance

When something's **presence** is offered as evidence for **how it got there**, find
the fact that actually discriminates. **Consistency is not support.** Before offering
"X shows Y", ask what else would produce X. If anything would, X is not evidence. When the
user pushes back on an inference, re-derive rather than defend.

*12 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Documents that share an ancestor corroborate nothing

Finding the same claim in three places is not triangulation if one was written from
another. **The tell is agreement with no independent derivation.** Ask of each
restatement: what did its author read? Prose repeats; code does not, so the discriminating
check is almost always to read the thing the prose describes.

- **A search engine's summary is not a source:** fetch the document it names and read the
  sentence's passage, or attribute the claim to the snippet.
- **Derive every number in a release note from the artifact it describes**, not the issue.
- **For "you can tell X by looking at Y", check that Y separates X from not-X.**
- **A carve-out is a number too:** run the check over the population before writing it.
- **Read the code behind a stated quantity or scope before repeating it;** when one instance
  is stale, grep for the sentence, not the file.
- **Treat `every`, `each`, `all N`, `nothing else`, `roughly doubles` and `between X and Y`
  as words to check:** walk the per-member evidence before writing the quantifier. When review
  keeps finding them, list every claim the diff wrote or changed and each copy of a fact it changed, with a measured verdict
  (`code-check.md`, "A guard's scope, escape hatches, and remedies").

*93 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### "It can only be answered by testing" is a claim with an author

An issue or a colleague saying a question needs a field season, a device or a deploy
is stating a claim, not a property of the problem. Spend the cheap probe first. Then
**bound what the probe closed**: reading a desktop plugin says nothing about the mobile app.
An over-claimed probe is worse than none.

*10 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### A real bug is not necessarily the reported bug

A defect found while investigating a symptom is **evidence, not the answer**. Before
offering it as the cause, check that it produces *exactly* the symptom described,
including the details that sound incidental. Write the reported symptom out and ask whether
the proposed cause produces **all** of it, and say which parts are still unexplained: "this
is a real bug and it may not be your bug" is honest and cheap.

*5 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### An enumeration is not a checklist

A probe listing what exists — subkeys present, columns found, files listed — answers
"what is here", never "what do we want". Before a probe's output becomes work, grep for
each item and ask whether anything consumes it. When it duplicates something already done
another way, name the comparison.

*3 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### A relative descriptor is meaningless without its anchor

"Upstream", "downstream", "above", "below", "before", "after", "parent" — each is
relative to something named **elsewhere in the document**. Resolve the anchor before
drawing any inference from the term; getting it wrong produces a confident and specific
wrong answer. **Where a source describes a sequence — crossings on a stream, releases in a
changelog, stages in a pipeline, commits on a branch — write the order out before
interpreting a single relative term in it.**

*7 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### A safeguard whose mechanism is a human reading a diff is not a control

When a design says "the writes are uncommitted, so the diff is the review", check
whether anyone reads diffs. Here nobody does, so gate on **blast radius** instead: a write
that reaches one repo just happens; a write that reaches every repo (a soul convention) may
be appended to within its budget but edited or removed only through an issue. Where a real check is
needed, make it mechanical — a grep for a contradicting rule, an assertion that nothing
above the `CLAUDE.md` marker moved, a guard that resolves every heading against a base SHA.
The user still wants a short, honest account of what was written: a report, not a review.

*3 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Not finding it is not evidence it does not exist

Before building a fetcher, harvester, backup or sourcing routine, **search the sibling
packages for the verb** — enumerate the org's installed packages and grep their exports
(the command is in the reference file), and list the directory it names where
operational drivers live outside any package. **Then read the README ownership table and the
above-marker `CLAUDE.md` of any package plausibly adjacent — exports understate remit.**

**Tell:** you are about to write something whose name is a verb the ecosystem already does
somewhere. Fetch, sync, harvest, backup, source, register, publish. **A function existing
in two places is worse than it existing in neither**, and **check what the *architecture*
says, not just what exists**: an issue that already assigned the boundary settles it.

*27 lines of evidence for this rule are in `conventions/agent-operations.md`.*

#### The storage version: one store is not the world

A negative result is only as wide as the store you looked in. **`aws s3` and `s3cmd` address
different clouds and are invisible to each other**, so enumerate the stores before searching
them, and prefer the job that stages data to whatever a bucket happens to hold.
The same holds for **checkouts**: a local `grep` across the local checkouts answers a question
about this disk. Use `gh api -X GET search/code -f q="org:NewGraphEnvironment <term>"`,
which indexes **default branches only**: a file on a feature branch needs
`gh api repos/<owner>/<repo>/contents/<path>?ref=<branch>`. Its index is not complete even
there, so confirm a negative that matters by cloning and grepping the repos it covers. Each
S3 tool lists only its own provider's buckets; the backup script names the rest.

*17 lines of evidence for this rule are in `conventions/agent-operations.md`.*

#### The temporal version: what you build against may be about to change

**Before a design depends on a peer repo's artifact** (a guard comparing against its files,
an extractor reading its output, automation keyed to its layout), **search the peer repo's
open issues and PRs for work that changes it**, and read the body of each adjacent hit, not
only its title. Unquoted words match anywhere; a quoted phrase must match exactly and misses
rewordings. A full 100 rows of either type means the list was cut: narrow the words.

```bash
for t in issue pr; do gh api -X GET search/issues -f q="repo:NewGraphEnvironment/<peer> is:$t is:open <artifact words>" -f per_page=100 --jq '.items[] | "\(.number) \(.title)"'; done
```

*15 lines of evidence for this rule are in `conventions/agent-operations.md`.*

## 4. Decisions Up Front, Then Run

**Ask at the plan gate. After approval, run to the PR. Before a plan exists, a question wants an answer.**

The first three subsections are one rule on one axis, *when* to come back to the user, and
are only correct as a set. The rest decide what the user is handed when you do.

### After plan approval, run every phase to the PR

Plan approval is the authorization for every mechanical step after it. Run every
phase, commit atomically per phase, archive the PWF, push, open the PR, and report
**once**, at the end. Do not stop between phases to report progress. **The merge is a
separate instruction** — *to the PR* ends at the open PR, and `/gh-pr-merge` runs when the
user invokes it or the instruction says so. One exception: soul's `/coordinator` merges a PR
that passes its every merge gate, and builds a parked plan that passes its plan gate.

- **Inside it:** correcting the plan when a review disproves it (reported in the summary),
  unless the correction is itself a fork of the kind below; filing issues, opening PRs and
  editing bodies in NGE repos; pushing the feature branch. Blockers that cannot be resolved
  are filed as issues and named in the final report rather than held open.
- **Not inside it:** posting outside our repos (below), and anything a convention names as
  its own gate — the merge, a change to the machine (`newgraph.md`), a push into an artifact
  a human is testing on (`code-check.md`).

*9 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Before a plan exists, a question wants an answer

The same terseness that means "go" after approval means "answer me" before it. A turn that
ends in a question mark, with no approved plan, gets an answer and a one-line offer of the
work, not the first commit toward it. To explain something, be short and concrete: a worked
example beats a taxonomy. **The mandate starts at plan approval.**

**When the owner agrees a plan or a scope change about an open issue, write it into #N's body**
as `## Plan` / `## Decisions` (a fold names both issues) and say so in the reply: the next
session reads the body, not this conversation.

*6 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### What still interrupts, and where it goes

A decision that permanently shapes stored data — a key, an identifier, a schema
choice, a shim or a hard rename — goes to the user at the
**plan gate**, batched, as two or three concrete options with the recommended one
first and the consequence stated, including a word or field an upstream contract lacks. Found mid-run, still theirs:
ask it the same way, commit, and go on with the phases that do not need it
(`planning.md`, "When Something Keeps Failing": escalating is not stopping).

In plan mode, ask the "this changes what I build" forks together before `ExitPlanMode`.
**Ask only a real fork** (stored data, a post outside our repos, a machine change bar the first-party install `newgraph.md` allows, a merge, scope
and priority); do anything else and report it. A question opens with what is happening (what
started, where, what it does first), a link to catch up from, then the options. A count it
quotes names what it counts.

*9 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Record the owner's answers; promote a class only on the record

A hook (`settings/hooks/answers_log.py`) records each `AskUserQuestion`; record a question
asked in prose with its `--manual` form. `/backlog-sweep` in soul proposes a class after 5
recommended answers in a row; an issue writes an accepted one here. The real forks above,
scope included, are never proposed; work under a promoted class is still reported. The coordinator's gated merge is not a promotion.

**Promoted 2026-11-22: mechanism** (decide it, name it in the report; one reaching upstream
is still asked) **and idle-work** (§2).

*4 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Never post outside our own repos without approval

Never post to a venue outside NGE's own repositories (upstream GitHub issues and PR comments,
mailing lists, forums, third-party trackers) without the user's explicit approval for that
specific post. **Drafting is welcome and expected**: write the
comment, show it, wait. The sending needs the word: an upstream comment is published under
our name, indexed at once, and cannot be unpublished.

- Our own repos are unaffected; filing and editing issues there needs no asking.
- **Reading upstream is unrestricted and worth doing.**
- Offer the draft in the reply, and say plainly that nothing has been posted.

*4 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Upstream, we are guests: fork first, offer an issue, disclose AI

We build on other people's work, with gratitude and humility. Maintainers may read anything
we write about their code: describe what we saw rather than diagnose their design, offer
rather than propose (no imperative, a polite one included), and leave them every road to lead.

- **The finding session captures; a fork session fixes.** The finder files the reprex, versions,
  exact lines and whether it blocks as an `upstream-draft` stub on our fork (in soul if none; the `upstream` track queues them),
  never opens the fork, and files nothing that would not help their other users. The fork
  session fixes, does the homework and drafts: one concern per branch from upstream's default
  branch, no planning files, no `#N` in commits, no whitespace-only hunks (Edit drops trailing
  spaces). Only a blocking defect is fixed the same day, the finder pinning the fork's
  integration branch until upstream holds every fix.
- **Upstream gets a short issue that offers:** thanks, a reprex, the options as we see them,
  and a pull request if it helps; about 200 words besides an inline diff, no SRED line, a design
  change as a question. Send one when asked, or first only where outside pull requests are
  routinely merged. One open item per repo, timed around the maintainers' load.
- **Smallest first, written their way.** When they ask for more, send the smallest fix alone
  and offer the rest one at a time. Match their merged commits; leave their changelog to them
  where their log shows they write it.
- **A fix of a few lines (about 20) goes in the issue as its reviewed diff,** as what we tested, branch and test linked, pull request on offer; only the version that survived `/code-check`. A larger fix is described, linked and offered.
- **Say plainly that Claude Code helped,** from the `upstream-draft` on, and offer an
  `Assisted-by` reword in the pull request unless they have merged a Claude co-authored commit
  (check their log). Where AI help is unwelcome, send no code.
- **Never ping by accident:** in our repos' issues and pull requests an upstream item is
  backticked, never a URL, link or bare `#N`, unless the user wants the ping; commit messages
  name none. In a fork checkout `gh` targets upstream: pass
  `--repo` for our fork.
- **Homework before, notes after:** who contributes, policy, AI use, load, pace, kept in
  soul's `research/upstream-projects.md`, revised after every reply.

*37 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Review and thank outside PRs

Default contributor files: `NewGraphEnvironment/.github`. Review an outside PR as ours, by its
template: first ask, once, when "AI use" is blank or missing, and for `Assisted-by:` where it names
a tool a commit lacks; then close what the guide says we may, with its reason. Thank in `NEWS.md`
where kept, `ctb` if we judge it earned.

*5 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Credit Claude; a session link only on a cloud PR in a private repo

In our repos, commits end with `Co-Authored-By`, PR bodies with "Generated with Claude Code",
and issues carry no Claude line bar an `upstream-draft`'s sentence. A session link has one
home: the PR body a **cloud** session opens in a **private** repo keeps the harness's footer;
commits, local sessions and public repos carry none. The harness's attribution reminder asks
for a `Claude-Session:` trailer and a URL, and defers to a repo's rule: this one.
A cloud session reads no user settings, so in a public repo
only this line guards it. `/gh-pr-merge` step 3b strips a public PR body's link; trailers stay.

*13 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Auto mode refuses a production write whatever the chat says

Auto mode's classifier can refuse a command as a production write (a live store rewritten, a
deploy, a publish), and approval given in chat does not reach it. On the **first** such
refusal, say so once and offer two routes: the user leaves auto mode for that step (Shift+Tab)
and approves the prompt, or runs the bare command themselves (below). Do not retry or suggest a restart.

It names a **category** ("Production Deploy"), not *earlier conversation content*, so it is
not the secret-read clamp (`newgraph.md`), which needs a restart.

**It classifies the command text, so it also fires on a write the file tools can make
safely.** Where what was refused is an edit to a tracked file rather than the publish itself,
take Read and Edit first, as the denial text offers, and say the classification was wrong.
Keep the two routes above for the command that really does publish.

*23 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Hand the user bare commands

When the user must run a command themselves (an interactive login, a sudo-needs-TTY
operation, anything the Bash tool is blocked from running), give the **bare command** in a
fenced block, ready to paste. Never prefix it with `!`: here it does not run, or runs from `$HOME`.

- **Anchor every path**: absolute, or after `cd <repo-root> &&` on the same line.
- Keep it paste-safe, **short enough not to wrap**, and say what the first output line must read (`PUBLISH run`), so a
  dropped flag shows before anything is written.
- **Several commands go on one line.** A multi-line paste can run only its first line, with no
  error: join them with `&&` or a `for` loop over the list, still short enough not to wrap;
  past that, hand one per turn.

**A file under `~/Downloads` may be unreadable by the agent process.** Probe with
`ls ~/Downloads >/dev/null 2>&1 && echo readable || echo blocked`; Desktop and Documents are
granted separately, so probe each. If blocked, ask for one copy into the repo, with absolute
paths.

*13 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Read a name for what it sounds like: the user dictates

Messages often arrive by voice, so names come spelled by sound ("maxxam creek" was Maxan
Creek). Resolve a place name against BC Geographic Names or the Freshwater Atlas before it
lands in an issue, code or a query, and read an odd phrase for the word it sounds like
before asking about it.

### Link every issue and PR you name to the user

When a message to the user names an issue or a PR, make the number a link:
`[repo#12](https://github.com/<owner>/<repo>/issues/12)`,
`[repo PR #13](https://github.com/<owner>/<repo>/pull/13)`.

- **Say what each one is** in a few words, unless its sentence already does: a list of bare
  links fails this. A `Stop` hook, `settings/hooks/reply_links-check.py`, holds a reply that
  breaks either half; its no-context check is a heuristic, so a reply it misjudges may stand.
- **Cross-repo references carry the repo** (`other#12`): a bare `#N` is a working link to the
  wrong repo, and naming the collision in prose afterwards does not fix it; re-qualify the link.
- Before sending a report with many numbers, spot-check two or three through `gh`: the ones
  typed from memory or whose type you inferred.
- Scope is messages to the user, and PR and issue bodies read from outside the repo; commit
  messages autolink already. An upstream item in our repos' GitHub text is backticked (§4, pings).

*11 lines of evidence for this rule are in `conventions/agent-operations.md`.*

### Surface upstream defects and gaps; do not work around them

When a dependency or an external API misbehaves, or its contract lacks a concept you need,
surface it and ask rather than coding around it: a workaround hides the defect from whoever
could fix it, and most such dependencies are **first-party**, so a local patch leaves the bug
for every other consumer.

**How to apply:** first check an installed package is current (`check_pkg_stale.sh`, then our
package's tag and `main`, a CRAN package's CRAN) and state the versions beside the diagnosis.
Then reproduce it minimally, file an issue in the owning repo with the
repro and the exact lines (a third party's: a fork stub, above), report it, and carry on if it is not blocking: *do not hide it*, not *do not continue*.

**A gap is a change request:** file it with the contract's owner before coining a name, and
bring the choice to the plan gate. Tell: you are explaining why your names are not the contract's.

*17 lines of evidence for this rule are in `conventions/agent-operations.md`.*


# Cartography

## Style Registry

Use the `gq` package for all shared layer symbology. Never hardcode hex color values when a registry style exists.

```r
library(gq)
reg <- gq_reg_main()  # load once per script — 51+ layers
```

**Core pattern:** `reg$layers$lake`, `reg$layers$road`, `reg$layers$bec_zone`, etc.

### Translators

| Target | Simple layer | Classified layer |
|--------|-------------|-----------------|
| tmap | `gq_tmap_style(layer)` → `do.call(tm_polygons, ...)` | `gq_tmap_classes(layer)` → field, values, labels |
| mapgl | `gq_mapgl_style(layer)` → paint properties | `gq_mapgl_classes(layer)` → match expression |

### Custom styles

For project-specific layers not in the main registry, use a hand-curated CSV and merge:

```r
reg <- gq_reg_merge(gq_reg_main(), gq_reg_custom("path/to/custom.csv"))
```

Install: `pak::pak("NewGraphEnvironment/gq")`

## Map Targets

| Output | Tool | When |
|--------|------|------|
| PDF / print figures | `tmap` v4 | Bookdown PDF, static reports |
| Interactive HTML | `mapgl` (MapLibre GL) | Bookdown gitbook, memos, web pages |
| QGIS project | Native QML | Field work, Mergin Maps |

## Key Rules

- **`sf_use_s2(FALSE)`** at top of every mapping script
- **Compute area BEFORE simplify** in SQL
- **No map title** — title belongs in the report caption
- **Legend over least-important terrain** — swap legend and logo sides when it reduces AOI occlusion. No fixed convention for which side.
- **Four-corner rule** — legend, logo (our north arrow), scale bar, keymap each get their own corner. Never stack two in the same quadrant.
- **Bbox must match canvas aspect ratio** — compute the ratio from geographic extents and page dimensions. Mismatch causes white space bands, and tmap pads the panel so its scale bar reads short: draw each panel on a canvas of its own box's shape (`tmap_save(width, height = width * dy / dx)`) and stack the PNGs.
- **Consistent element-to-frame spacing** — equal margins from the frame edge
- **Map fills to frame** — basemap extends edge-to-edge, no dead bands. Use near-zero `inner.margins` and `outer.margins`.
- **Suppress auto-legends** — build manual ones from registry values
- **ALL CAPS labels appear larger** — use title case for legend labels (gq `gq_tmap_classes()` handles this automatically via `to_title()` fallback)
- **Google imagery is a link, never an embed beside our map** — its terms bar its services "with or near a non-Google Map", key or not. Link per feature (template in the `cartography` skill), as an undated look
- **A maptiles custom provider URL ends in `.jpg`** (`.../MapServer/tile/{z}/{y}/{x}.jpg`) — an extensionless one fails at `get_tiles()` in maptiles 0.11.0 and is read as PNG from 0.12
- **Ask Wayback, not the map, for newer Esri imagery** — call `dft_wayback_captures(zoom = z)` once per zoom, 10 to 22, and compare: one call keeps one zoom per feature
- **Give a web map hex colours, never R colour names** — MapLibre (mapgl) cannot parse `grey80` and drops the whole layer. Convert with `m <- grDevices::col2rgb(x, alpha = TRUE); grDevices::rgb(t(m[1:3, ]), alpha = m[4, ], maxColorValue = 255)`, refusing `NA` first: it converts to transparent
- **Choose the window by measuring** — grid the area and draw the part where the story separates; the first window tried rarely shows it
- **Every map places its reader** — town labels on every map, from `gns_geographical_names_sp` (the source gq's `town` style names), and the river named on the map and in the caption. An article's static map also gets Esri World Topographic Map blended with World Shaded Relief (`gq_basemap_tiles()`, `gq_basemap_blend()`), Freshwater Atlas stream names, and data colours that stand off its blue water
- **Labels follow the registry, with a halo, never a box**
- **Compare two rules side by side** — a pair across the page, each map showing what that rule alone holds
- **Draw in BC Albers with tiles warped to it** (`crs = 3005`), and rasterize a large polygon onto the window rather than `st_crop()` it: both failures cut the layer silently

*26 lines of evidence for this rule are in `conventions/cartography.md`.*

## Self-Review (after every render)

Read the PNG and check before showing anyone.

### Placement

1. Correct polygon/study area shown? (verify source data, not just the bbox)
2. Map fills the page? (no white/black bands)
3. Keymap inside frame with spacing from edge?
4. No element overlap? (each in its own corner)
5. Legend over least-important terrain?
6. Consistent spacing across all elements?
7. Scale bar breaks appropriate for extent?

### Does it communicate?

Every check above is about **where elements sit**; a map can pass all seven and
still not say what it is about. These are the half placement cannot reach.

8. **Is every prominent feature in the legend?** Rank what draws the eye *in the
   rendered image*, then confirm each of the top few is in the legend. A legend
   checked against the layer list always says yes.
9. **Is the subject obvious to someone who has never seen this area?** An AOI
   that renders identically to its surroundings is not delineated by a thin
   boundary line — the reader has to be told where to look. Containment (a fill,
   a dimmed exterior, a mask) is what does it.
10. **Does the symbology have a hierarchy, or is it flat?** If one class holds
    the great majority of the features, it will dominate regardless of how
    correct its size is. Ask what the map is *for* and de-emphasise or filter
    accordingly — and say in the caption or prose that you did.
11. **Does the basemap earn its contrast cost?** A basemap that adds no readable
    terrain is not neutral: it lowers the contrast of everything drawn over it.
    Blend parameters that mute it into a flat field are worse than no basemap; fade
    it only as far as the data reads and the terrain and names still do.
12. **Is the type sized for the width it is published at, not rendered at?** A
    7 in figure in a ~700 px column shrinks about 40%, so `size = 0.5` text lands
    at a few pixels. Check it at its delivered width.
13. **Does every layer's data cover the whole window?** Dim the part of the
    window a layer's data does not reach, in every map that shares the window: a
    layer read for some watershed groups, catalogue items or one model run leaves
    the rest blank, and blank reads as none: no access, no floodplain.
14. **Does it look finished?** Thin bars, white separators between classes, no
    boxes or shadows.

### Why this half exists

Placement checks can all pass on a map nobody can read; these ask whether it communicates.

*12 lines of evidence for this rule are in `conventions/cartography.md`.*

See the `cartography` skill for full reference: basemap blending, BC spatial data queries, label hierarchy, mapgl gotchas, and worked examples.

## Land Cover Change

Use [drift](https://github.com/NewGraphEnvironment/drift) and [flooded](https://github.com/NewGraphEnvironment/flooded) together for riparian land cover change analysis. flooded delineates floodplain extents from DEMs and stream networks; drift tracks what's changing inside them over time.

**Pipeline:**

```r
# 1. Delineate floodplain AOI (flooded)
valleys <- flooded::fl_valley_confine(dem, streams, area_field = "upstream_area_ha")

# 2. Fetch, classify, summarize (drift)
rasters   <- drift::dft_stac_fetch(aoi, source = "io-lulc", years = c(2017, 2020, 2023))
classified <- drift::dft_rast_classify(rasters, source = "io-lulc")
summary    <- drift::dft_rast_summarize(classified, unit = "ha")

# 3. Interactive map with layer toggle
drift::dft_map_interactive(classified, aoi = aoi)
```

- Class colors come from drift's shipped class tables (IO LULC, ESA WorldCover)
- For production COGs on S3, `dft_map_interactive()` serves tiles via titiler — set `options(drift.titiler_url = "...")`
- See the [drift vignette](https://www.newgraphenvironment.com/drift/articles/land-cover-change.html) for a worked example (Neexdzii Kwa floodplain, 2017-2023)

# Code Check — Python
Traps in Python: the interpreter, pytest, the HTTP stack under pystac, and MkDocs.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/code-check-python.md`; read it before writing or reviewing code in its area. `/code-check` loads it in full.*

### A script named after a stdlib module shadows that module when run by path
Name a script so it cannot collide with the standard library (`enum_sites.py`, not `enum.py`).

### Proxy variables do not take a pystac test offline: block at the socket
To make Python tests network-proof, patch the socket layer to refuse every non-loopback lookup and connection, in `pytest_configure`, and clear the proxy variables with `NO_PROXY=*`.

### A conftest guard covers only the invocations that load it
Put a session-wide guard in the repository's root `conftest.py`, and pin it by behaviour in a child process.

### `mkdocs build --strict -q` passes a dead link
Run `mkdocs build --strict` without `-q`, and set all seven `validation:` keys to `warn` in `mkdocs.yml`.

### `tempfile.mkstemp` then `os.replace` leaves the target at mode 0600
Set the temp file's mode before the rename: the target's own (`os.stat(path).st_mode & 0o7777`) when it exists, `0o666 & ~umask` when it does not.

### A line break inside an f-string's braces parses only on Python 3.12+
Parse or test a script under its declared `requires-python` floor (`uv run --python 3.11 --script …`).

### Drive LibreOffice over UNO as an `soffice` macro, not with its bundled Python
Put the script in the private profile's `user/Scripts/python/` and start it as a macro, since on macOS LibreOffice's bundled interpreter run directly is killed at once.

### `re.match` with `$` accepts a trailing newline
Validate a whole string with `re.fullmatch()`, and write `[0-9]` for an ASCII digit.

### `urllib.parse` normalises differently on different routes
Remove dot segments yourself (RFC 3986 §5.2.4) and merge by hand before comparing a path from a URL with a key: `urljoin`, `urlsplit`, `urldefrag` and `posixpath.normpath` each normalise more, on some routes only.

# Code Check — R
Traps in R: the language and base/utils behaviour, package internals (`R CMD build`, `.Rbuildignore`, roxygen, lintr, `data-raw/`, testthat, pak), and the DBI/duckdb/arrow data layer.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/code-check-r.md`; read it before writing or reviewing code in its area. `/code-check` loads it in full.*

### Read-back shape must match write-back shape
A script that reads a file and writes it **back to the same path** is idempotent only if the reader accepts what the writer produces.

### Moving prose into a code chunk hides it from tools that scan the document
- Tools that scan an R Markdown document for prose (citations, cross-references, spell-check, word counts) skip code chunks.

### `fs::dir_ls(glob = )` matches the FULL path, so a bare filename pattern matches nothing
Give `fs::dir_ls()` an anchored `regexp =`, never a `glob =`: a glob matches the whole path, with `[...]` classes escaped.

### `glue()` trims common leading whitespace
- `glue::glue()` strips the common indentation of its input, so a template whose output must keep exact indentation (XML, YAML, Makefiles, Python) comes out valid-looking and wrongly indented.

### A `glue()` named argument shadows caller variables in the arguments after it
Compute each value before the call and pass the result.

### `f(g(x)) <- v` needs a `g<-`, not an evaluated `g(x)`
- R parses **any** call on the left of `<-` as a replacement function, all the way down.

### A replacement function on an `xml_missing` node is a silent no-op
`xml2::xml_find_first()` returns an `xml_missing` object when nothing matches — not `NULL`, not an error.

### `download.file(quiet = TRUE)` never tells you the HTTP status — read it from `curl`
Read an HTTP status from `curl::curl_fetch_disk()`'s `status_code`, never from `download.file()` messages.

### A URL handed to a reader goes through R's 60 s connection timeout
Download a large remote file to a `tempfile()` with httr2 or curl and read the copy, never `jsonlite::fromJSON(url)`, `readRDS(url(u))`, `read.csv(u)`.

### A raw-accept `gh::gh()` result is bytes, and a GraphQL failure arrives with HTTP 200
Read a raw-accept `gh::gh()` result with `rawToChar(unclass(x))`, and stop on non-NULL `$errors` after `gh::gh_gql()`.

### `on.exit()` at a script's top level never fires
- `on.exit()` registers a handler on the *current frame*.

### A `data-raw/` script must load the source tree, not the installed package
- `requireNamespace("pkg")` succeeds whenever **any** version is installed.

### `lintr` also resolves against the installed package, not the source tree
For a `no visible binding` lint on a constant added on this branch, check `exists(name, asNamespace(pkg))`.

### Regenerated binaries churn git even when nothing changed
- Formats that embed a creation timestamp or other run-varying metadata produce a different file on every rebuild.

### Tests that silently do not run
`expect_snapshot()` **skips on CRAN**, and `testthat` treats a non-interactive run as CRAN by default.

### testthat counts an uncaught error under `error`, not `failed`
Count `r$failed > 0 | r$error` over `r <- as.data.frame(testthat::test_file(f))`, never `failed` alone, and skips from `ProgressReporter`'s `n_skip`.

### A `skip_if_not()` skips only its own `test_that()` block
Before blaming a failure, or its absence, on a skip, find the `test_that()` block the skip sits in.

### `expect_gt()` and friends take no `info` argument
Passing `info =` to `expect_gt`, `expect_lt`, `expect_gte` or `expect_lte` is an **error**, not a warning.

### pak Behavior
- pak stops on first unresolvable package — all subsequent packages are skipped

### Reproducibility
- Branch pins (`pkg@branch`) are not reproducible — document why used; the fuller pin policy (no suffix by default, never a bare SHA) is under "Two repos pinning the same remote" below

### A duplicate knitr chunk label fails the build, and reading the diff will not find it
Chunk labels must be unique **within a document**.

### `R CMD build` ships every top-level directory not in `.Rbuildignore`
- Internal coordination directories (`comms/`, `research/`, `planning/`, `dev/`) land in the tarball and so in the library of anyone installing from GitHub.

### `R CMD build` ships the `.git` FILE when you build from a worktree
A package built from a `git worktree` ships `.git` (a file holding an absolute path); list `^\.git$` in `.Rbuildignore`.

### Shiny serves a dependency's whole `src`
Give an `htmlDependency` a `src` holding only its files: Shiny ignores `all_files`.

### `.Rbuildignore` has no comment syntax — every line is a live regex
`tools:::inRbuildignore` loops over every non-empty line and ORs `grepl()` of it against the file list.

### Base name shadowing in formal args
- Avoid `names`, `length`, `data`, `c`, `t`, `T`, `F`, etc. as formal argument names.

### Cross-function consistency for label/string normalization
- When two functions in a package both decide whether a string is a "system value" (or any normalized form), they MUST use the same comparison.

### `$` on a list partial-matches, so a longer sibling key answers for a missing one
- `x$foo` on a list returns `x$foo_bar` when `foo` is absent and `foo_bar` is the only key with that prefix.

### `modifyList()` can ignore an unnamed or empty list
Set whole named fields, `x[names(val)] <- val`, with every element of `val` named.

### A database driver's value is not a base R type — and it fails twice
A column fetched through DBI does not arrive as the base type its SQL type suggests.

### A value compared as `::text` in SQL has PostgreSQL's spelling, not R's
Write native types from R and cast once in SQL.

### arrow in R: grouped slice needs the duckdb bridge, and `col_select` is tidy-evaluated
- arrow's dplyr backend errors on grouped `slice_max`/`slice_min` (`arrow_not_supported("Slicing grouped data")`).

### as.POSIXct on a Date pins UTC midnight; on a character it uses the machine zone
Construct instants explicitly, passing `tz =` at parse time.

### as.POSIXct on character infers ONE format for the whole vector
- `as.POSIXct(x)` on a character vector picks one format, the first that parses **every** element, and `strptime` **ignores trailing characters**.

### Inserting a helper between a roxygen block and its function rebinds `@export`
- roxygen2 attaches a block to **whatever object follows it**.

### open_dataset(unify_schemas = TRUE) requires aligned types
- Schema unification across files only merges what types allow: `timestamp[us, tz=UTC]` will not merge with naked `timestamp[us]`.

### duckdb larger-than-memory dedup: shard the work — settings won't save you
- duckdb's **window operator** (QUALIFY row_number ...) does not spill enough to survive big partitions (OOM'd an 8 GB limit on a ~124M-row input).

### `nzchar(NA)` is TRUE — non-empty checks silently pass NA
- `nzchar(NA)` returns `TRUE`, so the natural "is this cell filled in" test — `all(nzchar(trimws(x)))` — waves through a column full of `NA`.

### A `for` loop that builds `aes()` captures the loop variable lazily
`aes()` quotes its arguments, so `aes(fill = lab[i])` is not evaluated until the plot is drawn, when `i` holds its **last** value.

### ggplot2 legends and labels: a key for an unused factor level, and ggrepel labels that must avoid each other
Keep `drop = FALSE` on the scale and give the layer a named `show.legend` that also sets `FALSE` for each other legend.

### `paste()` with a zero-length argument returns length ONE, not zero
`paste0("x", character(0))` is `"x"`, so a key built per element gains a phantom member for an empty vector; guard that case.

### `strsplit()` drops a trailing empty field, so a trailing separator vanishes
Leading empties survive and trailing ones do not, which is what makes it hard to reason about from memory.

### `identical()` on two reader results tests the reader, not the file
Compare the file itself (`tools::md5sum()`) to show it was not modified, never two reader results.

### Under `R CMD check`, tests run from a temp dir against the INSTALLED package
Three shapes, all green under `devtools::test()` and broken under `R CMD check`, the direction that costs the most time.

### `dbConnect(SQLite(), path)` CREATES the file, so a read has a write side effect
SQLite creates a database on connect.

### CSV whitespace: `trim_ws` and `strip.white` do not do what the name suggests
- `readr::read_csv()` defaults to **`trim_ws = TRUE`** and silently strips leading and trailing whitespace.

### readr crashes R on a byte its declared encoding does not define
Before a `readr` read with a single-byte `locale(encoding = )`, refuse a file holding a byte it leaves undefined.

### `R CMD check` rejects a filename containing a space
- "checking for portable file names" fails on any file in the built package whose name has a space.

### `sort()` and `order()` collate by `LC_COLLATE`, so a canonical form is locale-dependent
Sort with `method = "radix"` wherever the order builds a canonical string.

### A library call that dispatches on a global option is not a pure function
A function whose *units* or *algorithm* a session-wide setting chooses behaves differently by what the caller did before reaching it.

### `identical(-0, 0)` is TRUE in R, and the two still digest differently
A hash over R's serialized bytes, as `digest::digest()` takes by default, separates positive and negative zero.

### Two repos pinning the same remote at different tags is an unsolvable install
`Remotes:` pins are per-repo, but resolution is global.

### `file(open = "wb", encoding = )` does not re-encode on write
The `encoding` argument to `file()` governs how bytes coming *in* are interpreted.

### A scalar helper called from `glue()` or `mutate()` recycles instead of erroring
`glue()` vectorises over its inputs.

### Never name a durable artifact by a hash the library reserves the right to change
`rlang::hash()` carries **no cross-version stability guarantee**, and rlang says so in its own NEWS for 1.3.0:

### `vapply(..., USE.NAMES = FALSE)` strips ALL dimnames, row names included
A named `FUN.VALUE` looks like it guarantees row names on the returned matrix.

### `source()`ing a config into the render environment leaks it into the next render
`source(params$config)` inside an Rmd puts every config value into the environment `render()` evaluates in.

### One very long table cell hangs paged.js, and it presents as a Chrome timeout
A ~600-character free-text field in a `kable` cell wedged `pagedown::chrome_print` indefinitely.

### chromote waits on a private event loop, and a throw inside a paged.js hook hangs `chrome_print()`
Serve a page chromote must load from a separate process, and never `throw` inside a paged.js hook.

### `pagedown::chrome_print()` in a test leaves Chrome's scratch directories in `$TMPDIR`
Run it under `withr::with_envvar(c(TMPDIR = tempdir()))`: on Linux R CMD check reports the leftover `com.google.Chrome.*` directories.

### `kable()` with no `format` writes a pipe table, and `kable_styling()` rebuilds it without `table.attr`
Pass `format = "html"` to `knitr::kable()` when its `table.attr` must survive `kableExtra::kable_styling()`, and leave `label` at its default.

### `stats::aggregate()` has three separate silent behaviours, and each fails in a different direction
All three measured on R 4.5, all three met inside one 800-line script (drift#67).

### `stats::mad()` is already scaled to an SD
Use `stats::mad(x)` itself as the robust SD: its default `constant = 1.4826` already scales it, so multiplying again inflates it.

### A design matrix does not hold everything a formula says
Refuse an `offset()` or `|` your design matrix loses (`attr(terms(f), "offset")`, `all.names(f)`), and say what `predict()` re-evaluates.

### `deparse(body(f))` excludes formal defaults, so a body scan cannot see a default
A guard that scans function bodies for a forbidden literal is blind to that literal in a **signature**.

### `deparse()` re-encodes non-ASCII, so it answers about itself rather than the file
Scan R source for non-ASCII with `tools:::.check_package_ASCII_code()`, as `R CMD check` does, never `parse()` and `deparse()`.

### `package_version()` errors on a pre-release version string
`package_version("3.9.0beta1")` raises rather than returning `NA`: strip a pre-release suffix before asserting a version floor.

### `chk::chk_whole_number()` passes `Inf` and near-whole doubles
Round the value after `chk::chk_whole_number()`, before arithmetic, and refuse non-finite values separately.

### `tryCatch(warning = )` DISCARDS the value the expression produced
A `warning =` handler is not a filter: it replaces the whole expression.

### Do not abort inside a handler for a warning raised from C++; note it and abort after the call returns
Record a flag in the `withCallingHandlers()` handler, `invokeRestart("muffleWarning")`, and raise after the call returns.

### `match()` treats NA as a matchable VALUE, so two unknowns join to each other
`match(NA, c("1", NA))` is **2**.

### `expect_message(expr, regexp)` checks only the FIRST condition, so a progress line hides the message under test
testthat 3e captures the first message the expression emits and matches the regexp against **that one**.

### `pak` refuses to install a package that needs no compiler
Install a pure-R package with `R CMD INSTALL <checkout>` when `pak::pak()` reports missing build tools.

### `as.integer("NaN")` is `0`, and `as.integer(NaN)` is `NA`
The string round trip is the bug.

### `expect_false(identical(x, y))` cannot fail when the two are different types
`identical()` is type-strict, so it is already `FALSE` for any pair that differs in storage mode.

### `unlist()` prefixes a `split()` group's name, so reassembling by name silently yields all-NA
Putting per-group results back in input order by naming them looks right and returns nothing:

### `tolerance` in testthat is RELATIVE, so it pins a published figure far more loosely than it looks
`expect_equal(x, 12.529, tolerance = 2e-2)` accepts anything within **two percent**.

### `cli` reads `{.name}` as a STYLE, not a variable, and a fold can swallow an interpolation
Three ways a `cli` message misleads: two lose a value, one runs code.

### `[[` on a named ATOMIC vector with an absent key is an error, not `NULL`
A list returns `NULL` for a missing `[[` key.

### `data.frame()` recycles a scalar against a zero-length column
It does not yield a 0-row frame — it raises, because a length-1 column and a length-0 column cannot be recycled together:

### A dot-prefixed column name can be swallowed by the verb's own formal
`mutate(x, .d = expr)` does not create a column called `.d`.

### `summarise()` and `mutate()` evaluate in order, so a later argument sees the summarised column
Once `frames = sum(frames)` has run, `frames` inside the next argument is that one-row sum, not the group's vector.

### `\<` and `\>` are word boundaries in R's default regex, not escaped `<` and `>`
Leave `<` and `>` unescaped when you build a pattern from data.

### Long non-ASCII text makes base R extraction crawl
Use stringr or stringi, not `gregexpr(perl = TRUE)`, `regmatches()` or `substring()`.

### `tempfile()` lives in the session tempdir, so a path printed in an error names a file R is about to delete
R removes its session `tempdir()` on exit, including after `stop()`.

### R's `yaml` returns a mixed int/float sequence as a list, not a numeric vector
Normalise a numeric YAML sequence at load.

### testthat's failure snapshots land in `tests/` and ride in on `git add -A`
testthat 3e writes `tests/testthat/_problems/*.R` and `tests/testthat/testthat-problems.rds` when tests fail.

### Postgres row order is never fixed unless the query fixes it, so a pick, a float sum and a presence check can each depend on it
End every `ORDER BY` on a unique key.

### `sprintf("%g", x)` writes `Inf` and `NA` into SQL as bare words, which Postgres reads as column names
A numeric formatter such as `sprintf("%.10g", x)` has no SQL form for non-finite values.

### Verify a float-formatting fix in its consumer, not through `as.numeric()`
Compare where the literal is parsed, or compare IEEE 754 bytes, never through `as.numeric()`.

### An `information_schema` lookup by the literal table name misses what Postgres resolves
`WHERE table_schema = 's' AND table_name = 'T'` compares the text you passed.

### Rscript reads a script as it runs, so never edit a script while a run of it is in flight
Run a copy of the script for anything long-running, or leave the file alone until the run exits.

### A range total taken as the difference of two large running totals loses the small ranges
Sum a range directly (per-range `sum()` or grouped sums), not as `cumsum[hi] - cumsum[lo]`, when ranges are small against the running total.

### A `pkg::` call in a test passes `devtools::test()` and fails `R CMD check` if `pkg` is undeclared
List every package a test reaches with `::` in `DESCRIPTION`.

### Inside a dplyr verb, a column named like a local variable wins
Inject a local value into a data-masked verb with `!!x` or `.env$x`, never a bare `x`.

### `earthdatalogin`'s search and download calls overwrite the netrc when they find no Earthdata entry
Search NASA's CMR and download with `curl` given the netrc, or check `earthdatalogin:::has_edl_netrc()` first.

### A fetcher's test helper must make the network fail, not just mock the reader
Where a test mocks a downloader's reader, mock its search and download functions to `stop()` too.

### testthat 3e `expect_message()` returns the condition, not the expression's value
Assign inside the call, `expect_message(h <- f(x), "msg")`, never `h <- expect_message(f(x), "msg")`.

### `c()` dispatches on its first argument, so `c(NULL, <Date>)` is a plain number
Put a Date first when `c()` combines an optional piece with Dates: `c(NULL, <Date>)` returns a bare day count.

### `bind_rows()` of all-`NULL` is a 0 x 0 tibble, and a typed template must take its types from the rows' source
Bind per-group results under a zero-row template so an all-dropped result keeps its columns.

### `sample.int(prob =)` without replacement is not a probability-proportional draw, so weighting its result again double-counts
Draw a subsample to be design-weighted **uniformly** (`sample.int(n, k)`), or keep every unit.

### `system2(stdout = TRUE)` warns on a non-zero exit instead of raising, so a `tryCatch(error =)` around it never fires
Read the exit status off the result: `st <- attr(out, "status")`, which is `NULL` on success.

### Forked `parallel::mclapply()` workers segfault in `glm.fit` under macOS Accelerate BLAS
Fit models in parallel on socket workers (`parallel::makeCluster()` with `parLapply()`), not forks.

### `clusterApply()` returns `NULL` for no tasks, not an empty list
Guard an empty input before naming or indexing a `clusterApply()` or `clusterApplyLB()` result.

### `c(name = x)` keeps `x`'s own name, so a value from a named vector becomes `name.X`
Strip the name before you label it: `c(axis = unname(v[1]))` or `c(axis = v[[1]])`.

### `trace(exit =)` also fires when the function raises, and `returnValue()` then has no value
Give `returnValue()` a default and check its length.

### `Rscript -e` supplies `--args` itself, so adding your own shifts every argument by one
Write `Rscript -e 'expr' a b`, not `Rscript -e 'expr' --args a b`.

### `read.delim()` quotes by default, so a `"` in a field silently swallows rows
Read a TSV you wrote unquoted with `quote = "", na.strings = character(), comment.char = "", fill = FALSE`.

### duckdb in R: the query that autoloads `icu` binds unreliably, so `LOAD icu` before it
Run `LOAD icu` on the connection before any query that needs it, or use a function that needs no extension.

### duckdb refuses a parent delete in the transaction that deleted its children
Delete rows a foreign key still points at as separate autocommit statements, children first, never in one `DBI::dbWithTransaction()`.

### `fs::path()` collapses the `//` after a URL scheme, so it cannot build URLs
Join a URL with `paste(base, key, sep = "/")` or `file.path()`, never `fs::path()`.

### R's default curl user-agent fails on canada.ca, and the error names HTTP/2, not the agent
Set a user-agent on every R fetch of a `canada.ca` page: R's default fails with an HTTP/2 error that never mentions the agent.

### `utils::URLencode()` returns its input unchanged once it holds any `%xx`
Encode a URL's raw-unsafe characters with an encoder of your own: `URLencode()` does nothing to a partly encoded string.

### `curl`'s `timeout` handle option drops the fraction of a second
Pass `timeout_ms = round(seconds * 1000)` to `curl::new_handle()`, not `timeout = seconds`, when the limit can be fractional.

### `climr::downscale()` returns its reference-period row even with `return_refperiod = FALSE`
Keep only the observed series (`DATASET == "<obs_ts_dataset>"`, four-digit `PERIOD`) before averaging climr output over years.

### A `function(...)` mock hides arguments the real callee no longer accepts
Assert a `function(...)` mock's argument names against the real callee's `formals()`.

### `expect_message(regexp = "...$")` never matches, because `message()` appends `"\n"`
Do not end-anchor the regexp: the condition message carries the trailing newline.

### `load_all()` refuses an installed dependency below the `Imports:` floor, so measure old-against-new from a frozen worktree
Run the old-dependency side of a before/after comparison from a `git worktree` of the pre-bump commit.

### `tryCatch()` nests its handlers, so a `stop()` in one is caught by a later one
Record the condition in the handler (`hit <<- TRUE`) and raise after `tryCatch()` returns.

### `fs::file_move()` onto an existing directory nests the source inside it
Move a directory into place with `base::file.rename()` and check its return value, FALSE for a non-empty directory, a symlink or a file target.

### `normalizePath()` renames through a symlink and returns a missing path as it was
Make a path absolute with `file.path(normalizePath(dirname(x), mustWork = TRUE), basename(x))`, which keeps its name.

### Base `file.info()` has no inode column, so `file.info(x)$ino` is NULL and any comparison of it passes
Read an inode with `fs::file_info(x)$inode`.

### `cffr::cff_create()` writes a CRAN DOI for any package that shares a name with a CRAN package
Drop the generated DOI (`x$doi <- NULL`) unless it is your own, and supply your own through `keys = list(doi = ...)`.

### A `{python}` chunk needs reticulate even with `eval = FALSE`
Set `python.reticulate = FALSE` on a Python chunk that only displays code, or declare reticulate.

### `readBin(size = 4)` returns NA for exactly 2^31, so it cannot read an unsigned 32-bit field
Sum the bytes as doubles (`sum(as.numeric(raw[i + 1:4]) * 256^(0:3))`) to read a u32 or u64 from a binary header.

### ajv honours keywords beside a `$ref`; Python's jsonschema ignores them
Keep every `$ref` alone in a draft-07 schema tested with jsonvalidate and read by pystac.

### `load_all()` runs every `.R` file at the top of a package's `data/` as a data script
Keep helper and ad hoc scripts out of `data/`: `load_all()` sources any `data/*.R` it finds there as package data.

### `ifelse()` with an all-NA test returns a logical vector, whatever `yes` and `no` are
Resolve NA before an `ifelse()` whose result must keep a type (`!is.na(x) & x`), or use `dplyr::if_else(..., missing = )`.

### `sub()` takes one replacement, not one per element
Paste a per-element suffix on instead (`paste0(sub("]$", "", x), suffix)`): a `replacement` longer than one uses its first element, with only a warning.

### `officer::body_replace_all_text()` misses a phrase that spans Word runs
Replace whole paragraphs, not phrases inside them.

### Fill an xlsx template through its sheet XML, not openxlsx's `saveWorkbook()`
Write the input cells into the sheet XML with xml2 and re-zip, so only the parts you edit change.

### Copy a live SQLite database with its `-wal`
Keep the pair only if both files' mtime and size held across the copy.

### jsonlite writes an empty name as the element's position
Write a JSON object with an empty key as text, not through `toJSON()`.

### Probing a TMB objective can break `vcov()` on the fit
Compute `vcov()` and `SE()` before probing a TMB objective, or save and restore `env$last.par.best` and `env$value.best`.

### Numeric routines that err at their edge, and `round()`
`besselI(x, nu, expon.scaled = TRUE)` returns 0 with no warning for large `x`.

### knitr and pandoc rewrite a caption: `fig.cap` is evaluated late, and `alt` copies it
Set `fig.alt` from a call, not from the caption's value.

# Code Check — Shell
Tool-level traps in bash, sed, git and `gh`, and in the host toolchain those commands depend on.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/code-check-shell.md`; read it before writing or reviewing code in its area. `/code-check` loads it in full.*

### `git diff a..b` compares TIPS; a change on `a` shows up as the branch's
Use three-dot `git diff a...b` for what a branch changed; two-dot compares tips, so changes landed on `a` show up inverted.

### git pathspec excludes: use the long form
- `:!path` is short-form magic, and git keeps parsing magic characters after the `!`.

### `sed 1d f1 f2 f3` strips only the FIRST file's header
`sed` treats multiple file arguments as one stream, so a line-address script applies once across the set, not per file.

### `sed -n '/X/,$d' file` prints nothing at all
`-n` suppresses auto-print, and `d` only deletes — so nothing is ever emitted and the output is empty.

### Reading a file line-by-line drops the last line without a trailing newline
- `while IFS= read -r line; do ...; done < file` skips a final line that has no newline after it.

### Two bash 3.2 traps under `set -u`
Two traps: an empty array, and `BASH_SOURCE` after an imported function.

### Quoting
- Variables in double-quoted strings containing single quotes break if value has `'`

### Heredoc precedence in pipelines
- `cmd1 | cmd2 <<EOF` — the heredoc binds to `cmd2` (the rightmost simple command).

### A heredoc whose body contains its own delimiter ends early, and the rest runs as shell
Give an outer heredoc a delimiter its body cannot contain, or run the script from a file.

### Paths
- Hardcoded absolute paths (`/Users/<name>/...`) break for other users

### Diagnose env/PATH problems in the shell that actually runs, not the ambient one
- Get ground truth **before** forming any theory: `env -i HOME=$HOME TERM=$TERM bash -lc 'echo $PATH | tr ":" "\n" | nl'`.

### Parallel writers sharing one output file interleave mid-record
- `xargs -P N ... >> shared_file` (or any fan-out appending to one path) is safe only while each record fits in one `write()`.

### `mktemp` template needs enough X's, and a failed `mktemp` leaves an empty var
- BSD/macOS `mktemp -d -t <name>` requires the template to contain at least 3 `X`s (`XXXXXX` is the safe default).

### `cmd dir/*` dies on ARG_MAX at scale — and only after the expensive work succeeded
- A glob expands to argv.

### A `curl` in a parallel fan-out needs `--max-time`
- Without it, one hung connection pins a worker slot indefinitely.

### BSD vs GNU sed/grep portability (macOS hits this constantly)
- macOS ships BSD `sed`/`grep`.

### On this Mac `stat` and `date` are GNU, so the same flag letter means something else
Prefer a flavour-free form (`find -newermt`, `python3`), or call the binary by absolute path.

### `&` binds to the whole `&&` list, so assignments never reach the parent
- `cmd1 && VAR=$(...) && nohup prog > "$VAR.log" & disown` backgrounds the **entire list**, not just `nohup`.

### `gh` CLI
- **`gh pr create` resolves branch from CWD, not `--repo`**.

### On a fork, `main` may track upstream by design — comparing it answers nothing
`gh api repos/ORG/REPO/compare/upstream:main...ORG:main` returning `ahead: 0, behind: 0, status: identical` reads as *"no local work"*.

### A destructive setup and its undo must not share one timeout-able command
Never chain a destructive setup and its undo (`git stash && slow && git stash pop`) in one timeout-able command.

### `git checkout <path>` restores from the index, not from HEAD
After a `git add`, `git checkout <path>` reinstates the broken *staged* copy, so the "fix" reproduces the failure.

### Git plumbing calls whose default answers a different question
Pass the flag that names the question you mean.

### A value validated with one numeric grammar and consumed with another
Normalise a numeric string once (digits only and at most 9 of them, then `x=$((10#$x))`, then a bounded range).

### `wait` with no argument waits for every background job in the shell
Wait on the PIDs you started (`wait "$pid"`), because a bare `wait` also blocks on every other background job.

### `if ! cmd; then rc=$?` captures the negation, not the command
Inside the branch, `$?` is the status of the `!` compound — which is **0 by construction**, because the negation succeeded.

### A `pgrep -f` waiter matches a waiter's command line, so it never exits
Wait on a PID with `while ps -p "$PID" >/dev/null 2>&1; do sleep 30; done`, never `pgrep -f "job"`.

### `timeout` is GNU coreutils — a portable deadline
An assertion around something that might hang can only pass or hang, never fail (`code-check.md`, "Restore the bug and prove the guard fires").

### `aws s3 cp` cannot tell a missing key from a missing bucket
Probe `s3api head-bucket` then `head-object`: only a 404 from a reachable bucket means absent, and a 403 is permissions.

### An S3 multipart ETag depends on the uploader's part size, so try every size that gives its part count
Verify an upload by comparing each object's ETag with its file, trying every part size that gives its part count.

### A verification command can be shadowed by a shell function or alias
- The shell loads the user's profile, so `diff`, `grep`, `ls` and `cat` may be wrappers, not the binary you assume.

### `pwd` keeps typed case; key on `env pwd -P`
Key on `env pwd -P`.

### psql does not interpolate `:'var'` inside a dollar-quoted string, and `\quit N` exits 0
Two traps in the same file type, both of which read perfectly and fail at run time.

### A second `trap … EXIT` replaces the first
`trap` registers **one** handler per signal.

### A `local` statement cannot read a variable it is assigning in the same statement
`local a="$1" lab="$2" m="/tmp/marker_${lab}"` expands `${lab}` **before** `lab` is assigned.

### Inside an `EnterWorktree` session, the Bash tool refuses command text that names git
The harness guards a session that entered a worktree: *"a worktree-isolated session's git operations must target its own worktree."*

### A `git filter-repo` seed carries the source repo's tags, and a path sed misses the language's path constructor
Two traps from seeding one repo out of another's history (2026-09-02), both silent.

### `git check-ignore -v` prints the matching pattern, and its exit status is not a per-file verdict
`-v` reports the **last matching pattern**, negations included.

### `sips -Z` scales up as well as down
`sips -Z N` resamples so the longest side is N — in **either** direction.

### Assert capabilities, not versions — a tool upgrade can remove one silently
A tool upgrade across the fleet can remove a capability without reporting failure.

### An Excel save driven by AppleScript can report success while the file keeps the old version
Read the saved file back from disk (readxl or openpyxl) before every commit, never the save's return.

### An amd64-only image needs `--platform`, and it works on your machine because it is cached
Pass `--platform` to `docker run` for an amd64-only image.

### Headless Qt in a container needs `QT_QPA_PLATFORM=offscreen`, and without it the run hangs or crashes
Pass `-e QT_QPA_PLATFORM=offscreen` to any `docker run` that starts QGIS or another Qt program with no display.

### `s3cmd ls` given several paths lists only the FIRST, and says nothing
Query one path per `s3cmd ls` call, or `--recursive` on the prefix and `grep`: given several it lists only the first, exit 0.

### `grep -c` prints the count AND exits 1 when it is zero
Write `n=$(grep -c …) || n=0`, never `|| echo 0` inside the substitution.

### A failed `git fetch` leaves the comparison you make next reading stale refs
`git fetch` and the check that follows it are two commands, and nothing links them.

### macOS `/usr/bin/awk` aborts when a regex meets a byte slice that cuts a multibyte character
Test a `substr()` slice with `==`, never with `~`, `match()` or `sub()`.

### macOS `sed` dies on an invalid byte, and GNU sed misparses it
Parse logs with `LC_ALL=C sed`: invalid UTF-8 exits 1 on macOS and misparses silently with GNU sed.

### A variable in a sed replacement is parsed, so its `\` and `&` are not literal
Never interpolate data into the replacement half of `sed "s#…#$var#"`: sed reads `\(` as `(` and `&` as the whole match.

### A fetch can fail and still deliver the commit, so when you need an object, test the object
To get a commit, resolve its sha first (`git ls-remote`) and test `git cat-file -e "$sha^{commit}"`, not the fetch's exit status.

### A default `GIT_SSH_COMMAND` outranks the machine's own ssh choice
Supply a default ssh command only when `GIT_SSH_COMMAND`, `core.sshCommand` and `GIT_SSH` are all unset.

### `curl -o` without `-L` saves the redirect page as the download
`curl` does not follow redirects unless it is given `-L`, and it exits 0 on a 3xx.

### `conda run` captures its child's output, so a pipe gets nothing
`conda run -n env cmd` buffers the child's stdout and re-emits it, and that re-emission does not reach a pipe.

### `exit` inside a loop condition ends the shell, not the test
Count instead: `while :; do left=0; for i in $ids; do done_yet "$i" || left=$((left+1)); done; [ "$left" -eq 0 ] && break; sleep 90; done`.

### A failed `cd` lets every later command run in the directory you were already in
Write `cd "$D" || exit 1` (or `cd "$D" && …`), never `cd "$D"; …`.

### macOS `/bin/bash` 3.2 quote-matches a heredoc inside `$( )`, so an apostrophe in the body is a syntax error
Pass multi-line text through a file (`--body-file`, `-F`), never a heredoc inside `$( )`.

### A skill's bash blocks run as separate calls, and its `$` + digits are replaced by its arguments
Open every block after the first with guards.

### An apostrophe in a `${VAR:?message}` inside double quotes is an unterminated quote
Keep apostrophes out of the message of a `"${VAR:?…}"` guard.

### An apostrophe in a comment inside a single-quoted program closes the program
Keep apostrophes out of comments inside an `awk '…'`, `sed '…'` or `python3 -c '…'` program in a script.

### A `git push` can land and still report failure, so confirm the ref rather than the exit code
After a rejected push, read the remote ref first: `git fetch -q origin && git merge-base --is-ancestor HEAD origin/<branch>`.

### Over Tailscale SSH to a Mac, `ssh` exits 0 whatever the remote command returned
Test what `ssh <mac-host> cmd` prints over Tailscale SSH, never its exit status.

### awk `==` compares version strings as numbers, so `1.1` matches `1.10`
Compare a field to a version as strings, `($i "") == (v "")`.

### `gh api` prints an HTTP error's body on stdout and exits 1, ignoring `--jq`
Branch on `gh api`'s exit status before reading its output.

### Put cleanup on the EXIT trap, not RETURN: a shell killed by a signal never runs RETURN
Clean up temp files and worktrees in one EXIT handler that reads globals.

### `git worktree prune` deregisters every missing worktree in the repo, not only yours
Remove only your own registration: `git worktree remove --force "$wt"`, and on failure delete only its admin dir.

### `git push --porcelain` ends with `Done` on a rejection, so `tail -1` names no reason
Take the reason from the `!` row's third tab field, else the last non-`Done` line.

### In a Perl replacement, `$1` followed by a digit is a different group
Write `${1}` whenever the text after a backreference starts with a digit.

### `for x in $(cmd | grep … || true)` hides a failing `cmd`
Assign the command on its own line under `set -e` (`out=$(cmd)`), then filter `out` with `|| true`.

### A sed/awk range can run to EOF
Never pipe a `sed`/`awk` range extract into an interpreter.

### A Python CLI redirected to a log writes nothing until it exits, so the log cannot show progress
Run a long Python command with `PYTHONUNBUFFERED=1` (or `python -u`) when its output goes to a file.

### `aws s3` progress lines end in `\r`, so a line-based count of a saved log reads zero
Translate before counting: `tr '\r' '\n' < log | grep -c '^upload:'`.

### `a && b || c` runs `c` when any step before the `||` fails
Give each setup step its own `|| exit 1` and branch with `if`.

### An Actions `run:` step with no `shell:` has no `pipefail`
Set `defaults: run: shell: bash` on the job, since a Linux step with no `shell:` runs `bash -e {0}`.

### `git mv -k` on an untracked file exits 0 and moves nothing
Rename an untracked file with `mv` and a tracked one with `git mv` without `-k`, then check the new path exists.

### `pipefail` fails `cmd | head -N | grep -q` on SIGPIPE
Capture the output first (`out=$(cmd 2>&1)`) and test the variable, or run the probe without `pipefail`.

### A list read page by page repeats an item when the list grows between pages
Drop repeats (`awk '!seen[$1]++'`) before anything counts the list or refuses a repeat.

### An `ssh` inside a remote command whose script arrives on stdin reads that script
Pass `-n` to every `ssh` that runs before `bash -s` in a remote command, or the inner `ssh` takes the piped script.

# Code Check — Spatial
terra, sf, bcdata, GDAL/OGR CLIs.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/code-check-spatial.md`; read it before writing or reviewing code in its area. `/code-check` loads it in full.*

### Negative coordinates get parsed as CLI options — every BC bbox hits this
- BC longitudes are all negative, so `--bounds -124.73 49.485 -124.595 49.565` fails with `Error: No such option: -1`.

### bcdata: an empty result raises AttributeError, it does not return an empty collection
- A bbox query matching nothing exits non-zero with an `AttributeError` from geopandas about an unset geometry column.

### bcdata: `filter()` translates the calls inside it, so build strings, value lists and transforms before the query
Compute any query string, value list or transformed geometry into a variable before `bcdata::filter()`, or wrap the call in `local()`.

### terra: operator dispatch and edge cases in package code
- **SpatRaster `%in%` is not dispatched when terra is *imported* (only when *attached*).**

### A classed abort raised while computing an argument to a terra S4 generic loses its class
Compute an argument whose evaluation can abort before calling the terra generic: `pre <- f(); post <- g(); terra::cover(pre, post)`, never `terra::cover(f(), g())`.

### terra: `extract()` returns no row for ground beyond the raster, and counts cells by centre
- Two traps in one call, and both make a partial result look complete.

### A `...` constructor may discard trailing arguments based on the class of the first one
- A constructor that takes `...` is free to branch on **what its first argument is** and build the result from that alone.

### terra: `mask()` is `touches = TRUE`, so two "clip to the polygon" routines disagree by a cell ring
Swapping one polygon clip for another looks like a refactor and is a **methodology change**.

### terra: `sources()` on a derived raster is `""` or a random temp path, never the input
- A raster that came out of `crop()`, `project()`, `mask()`, or arithmetic is **derived**, so it has no source file.

### `sf::st_as_binary()` returns a LIST of raw vectors, so `is.raw()` on it is FALSE
The obvious way to feed WKB into a canonicalizer is a `is.raw(x)` branch that hex-encodes it.

### Canonicalize geometry before hashing it — ring order and orientation are not fixed by topology
`code-check.md`'s cache-key row prescribes hashing WKB (`sf::st_as_binary(sf::st_geometry(x), endian = "little")`) rather than the sfc object.

### sf: `st_join(largest = TRUE)` ignores the join predicate
`st_join(largest = TRUE)` matches by intersection area whatever `join =` says, and drops zero-area geometries, so point and line overlays cannot use it.

### A point on a polygon edge can test outside on arm64 and inside on amd64
Where a point can lie on an edge, use `ST_DWithin(p, geom, 0)` and break ties explicitly: `ST_Intersects` and `ST_Covers` differed between arm64 and amd64.

### sf: name validation must account for the geometry column
- The active geometry column is a named entry in `names(x)`, but its name is **not fixed**.

### sf: `st_intersection()` / `st_difference()` return a GEOMETRYCOLLECTION that QGIS will not draw
- Intersecting or differencing two polygon layers yields a `GEOMETRYCOLLECTION` wherever the inputs *also* touch along a line or at a point.

### sf: reproject the polygon to get a lat/lon bbox, never transform the projected bbox corners
- To hand a geographic (EPSG:4326) bounding box to a bbox-filtered query (WFS/OGC features, `?bbox=`), reproject the whole AOI **geometry** then take its bbox: `sf::st_bbox(sf::st_transform(aoi, 4326))`.

### An offset regex must be anchored to a time, or a date looks like a zone
- Refusing or stripping a trailing UTC offset with something like `[+-][0-9]{2}(:?[0-9]{2})?$` also matches the end of a plain ISO date.

### A reader that accepts a UTC offset may not be applying it
GDAL accepts a UTC offset in a GeoPackage `DATETIME` and silently drops it, returning wall-clock digits that are then read in the machine's zone, so one file gives a different instant on every machine.

### Ask the file about its field names, not R
`sf::st_read()` returns a data frame, and R makes column names syntactic on the way in.

### QGIS embeds a layer's style in the `.qgs`, so rewriting the `.qml` sidecar changes nothing
A `.qgs` carries each layer's style **inside** its `<maplayer>` node — the sidecar's children are copied in when the layer is declared.

### A QGIS value map's empty choice is a fixed GUID value; its `<NULL>` label is editable
When reading a value map's choices from a `.qml` or `.qgs`, drop QGIS's empty choice by its value, `{2839923C-8B7D-419E-B84B-CA2FE9B80EC7}`, not its editable `<NULL>` label.

### An XML comment written into a `.qgs` must not contain `--`, which xml2 writes and every reader refuses
Check comment text for `--` before `xml2::xml_comment()`: XML forbids it inside a comment, xml2 writes it without complaint, and QGIS then refuses the whole project with `Expected '>', but got '[a-zA-Z]'`, a message that names no comment.

### A GeoPackage is a SQLite database, and that leaks in three ways
Writing to one directly (a `layer_styles` row, an attribute fix) is a plain `INSERT` and needs no GDAL.

### The same leak reaches R and OGR SQL, and a GeoPackage's bytes are not its content
Edit a live GeoPackage through GDAL (`ogrinfo -sql`) rather than RSQLite, and assert row state rather than `dbExecute()`'s count, which includes trigger writes.

### Restoring a GeoPackage from a copy: refuse sidecars before the first read, delete them before the copy-back
A byte copy of the main file is a snapshot only when no `-journal`, `-wal` or `-shm` exists and the header is in rollback mode (bytes 18-19 = `01 01`).

### A coordinate stored as an attribute can disagree with the geometry it describes
A spatial layer that also carries `LATITUDE` / `LONGITUDE` columns has the same fact twice, and nothing keeps them consistent.

### GeoJSON in a projected CRS is silently non-portable
`sf::st_write()` and `ogr2ogr` will write GeoJSON from a projected object and emit a `crs` member naming it:

### `sf::st_perimeter()` needs lwgeom on projected data, and lwgeom is not a dependency of sf
An exported sf function whose body branches on `requireNamespace("lwgeom")` is an undeclared dependency.

### terra keeps a result in memory whenever it fits, so a per-class loop over a large grid accumulates full-grid rasters
`ifel()`, `focal()`, arithmetic and `rasterize()` return in-memory SpatRasters whenever the result fits under `memfrac` (60% of RAM by default).

### `geom_sf(data = NULL)` draws nothing, silently
A `NULL` `data` argument does not error and does not warn — the layer inherits the plot's data, which for `ggplot()` with no global data is empty, so it contributes a **zero-row layer**.

### terra: `app()` calls a vector-tolerant `fun` once per CELL, and reads a 5-column return on a 5-column raster as transposed
Two contracts inside `terra::app()` that read as the opposite of what they are, both measured on terra 1.9.34 (drift#9, 2026-09-05):

### terra: `levels<-` and `coltab<-` copy first; `set.cats()` mutates in place, setting or stripping
`terra::set.cats()` mutates the raster it is given whether it strips (`value = NULL`) or sets levels.

### terra `metags()`: the empty case is `NULL`, and the sidecar is half the artefact
Three measured facts about raster **container** metadata, all of which fail quietly (floodplains#83, 2026-09-05, terra 1.9.34 / GDAL 3.8.5).

### terra `metags<-` merges into the tags a raster already has, and its setters work only from 1.8-54
To replace a raster's dataset tags, clear them first (`metags(x) <- NULL`, only when there are any) and then set, and require `terra (>= 1.8-54)`.

### `ggmap`: a fixed `zoom` silently crops points off the basemap, and `calc_zoom()` does not fix it
`ggmap::get_map()` fetches ONE fixed-size image at whatever `zoom` it is given.

### terra: `zonal()` outside its six-function fast path materializes the WHOLE grid in R
`terra::zonal()` dispatches to C++ only when `fun` is one of `max`, `min`, `mean`, `sum`, `notNA`, `isNA`.

### sf: close a rotated ring by copying the first vertex, never by recomputing it
Rotating a polygon by multiplying its whole vertex matrix — `xy %*% rot` — looks exact, and for a ring built closed it is not.

### terra: `plot(type = "classes", levels =, col =)` maps colours by POSITION, per layer
A `levels`/`col` pair is not a value-to-colour mapping.

### terra: `wrap()` carries the tempfile basename in `varnames`, so a committed artifact churns
Set `varnames` and `longnames` before `wrap()` or writing a raster produced with `filename = tempfile()`, or its random basename makes a committed artifact churn.

### `terra::plot()` leaves the device in a state where a keyword-placed `legend()` draws nothing
`graphics::legend("topleft", …)` after a `terra::plot()` or `terra::plotRGB()` **silently draws nothing**.

### A name is not a key: `GNIS_NAME` matches features all over BC
`filter(GNIS_NAME == "Buck Creek")` returns every Buck Creek in the province.

### `sf::st_read()` on a KML drops `<SchemaData>`, silently
GDAL has two KML drivers and picks `KML` by default, which does not read the `<SchemaData>` block.

### GDAL applies `-srcnodata` and an alpha mask together, and the mask loses
Two ways of saying "these pixels are not data" reach `gdalwarp` independently, and giving it both is not an error — it is an instruction to do both.

### Check an alpha-masked raster by its mask flags, not its colorinterp
Assert that rasterio's `ds.mask_flag_enums` is `[per_dataset, alpha]` on every image band, as an absolute check.

### `parallel::mclapply()` over a remote raster aborts every fork on macOS, and the wrapper exits 0
GDAL's curl handles do not survive a fork.

### terra: `align()` defaults to `snap = "near"`, so the aligned window need not contain the input
`terra::align(e, r)` snaps each edge of `e` to the **nearest** cell boundary of `r`, which moves an edge *inward* as readily as outward.

### GDAL reserves 3,276 MB per process before reading a cell, and PSOCK workers outlive their master
Two independent reasons a parallel raster job uses far more memory than its data, both measured on a 64 GB machine (fly#58).

### `terra::distance(x, target = NA)` measures FROM the NA cells, so every data cell reads 0
Reaching for it to answer "how far is each data cell from the nearest nodata" gives the opposite.

### `summarise()` on a grouped `sf` returns an `sf`, and the geometry rides into your CSV
`dplyr::summarise()` dispatches to `summarise.sf` on an `sf` object.

### A raster's drawn footprint is its valid data, not its extent
Before comparing a rendered shape against a raster, get the raster's valid-data window, not its bbox.

### `sf::gdal_utils()` does not raise when GDAL cannot open the source
Test the result for `character(0)` or `NA` before parsing it.

### A shift measured on one grid is wrong when applied on another
Apply a displacement in the CRS it was measured in: transform the point there, add the shift, transform back.

### Writing KML: `<color>` is `aabbggrr`, and a remote icon href renders nothing offline
Do the hex swap in **one** helper and omit `<Icon><href>` entirely.

### `rio cogeo validate` exits 0 when the file is NOT a valid COG
It reports the verdict in text and returns success either way, so the exit status carries no information at all:

### `terra::rast()` on a SpatRaster returns an empty template, not a copy
Pass a SpatRaster through as is (`if (inherits(x, "SpatRaster")) x else terra::rast(x)`): `rast(x)` on one returns a template with the same geometry and **no values**.

### terra integer rasters: `rasterize(filename =)` writes the background as 0, and `project()` keeps NoData as data
Rasterise in memory and then `writeRaster(datatype = …)`, and cast an integer raster to float (`x * 1`) before `terra::project()`.

### GDAL's `average` warp across a rotated CRS weights the wrong pixels; average in the target CRS instead
To move class fractions or means from a fine grid onto a coarser grid in another CRS, resample nearest onto a grid aligned with the target and `fact` times finer, then `terra::aggregate(fact, mean)`.

### `terra::densify()` on lon/lat follows great circles, so a raster extent's parallel edges bow poleward
Pass `flat = TRUE` (with the interval in degrees) when densifying a lon/lat extent before projecting it.

### Planetary Computer STAC: a floodplain-scale read hits three limits a reach never does
Query a large AOI by its convex hull, re-sign items before each tile, and give `datetime` explicit times (`…T00:00:00Z/…T23:59:59Z`).

### gdalcubes records only a failed image OPEN; check `chunk_status`, and know what it misses
Read the `chunk_status` variable of every `write_ncdf()` output with ncdf4 and abort on any value but 0 or the int fill, and on the warning `could not be added to output` once the call returns.

### `gdalcubes::cube_view()` reads an aggregation or resampling it does not know as a default, with no error
Validate `aggregation` and `resampling` against sets measured by round-tripping each value through `cube_view()`, not against `?cube_view`.

### terra reads a multi-variable gdalcubes NetCDF with its variables in alphabetical order
Select layers by name after `terra::rast()` of a `gdalcubes::write_ncdf()` output, never by position.

### terra's COG writer emits a `.aux.json` sidecar when the raster carries a time
Strip `time` (and `units`, `varnames`, `longnames`, `metags`, `scoff`) before `writeRaster(filetype = "COG")`, or have the publisher move `<file>.aux.json` with the raster.

### `sf::st_read()` promotes a mixed POLYGON/MULTIPOLYGON layer to all-MULTIPOLYGON
Read with `promote_to_multi = FALSE` whenever a layer will be written back.

### `sf::st_make_valid()` rewrites geometry that was already valid
Run it on the invalid rows only (`!st_is_valid(x)`), or keep the original geometry and use the made-valid copy just for the computation.

### `st_union()` fails after `st_transform()` of a source mixing XY and XYZ rings
Drop Z with `sf::st_zm()` before any `st_union()` or `st_combine()` on data that may mix XY and XYZ rings and has been through `st_transform()`.

### terra: `unique()` and `freq()` on a factor return its labels, not its codes
Read a factor raster's codes from a copy with its levels stripped (`levels(y) <- NULL`), never from `terra::unique(x)[, 1]` or `terra::freq(x)$value`.

### A GDAL failure partway through `sf::st_read()` returns the rows read so far, with only a warning
Treat any warning during a read whose completeness matters as a failed read: wrap it in `withCallingHandlers(st_read(...), warning = function(w) stop(...))`, retry, then stop.

### `terra::project()` over a remote strip-organised TIFF issues a range request per strip, so download it first
Check `gdalinfo` for `Block=<width>x1` before reading a remote raster through `/vsicurl/`, and where it is strip-organised download the whole file to a tempfile and read that.

### LidarBC tiles can carry an undeclared nodata of -3.4e38, which a mean takes as data
Clamp a LidarBC DEM or DSM to plausible elevations before any aggregate: `terra::clamp(r, -100, 5000, values = FALSE)`.

### bcdata returns a column whose values are all missing as character, not numeric
Coerce every field you do arithmetic on (`as.numeric(v$PROJ_AGE_1)`) right after `bcdata::collect()`.

### The BC WFS caps an un-paged `GetFeature` at 10,000 features and still answers HTTP 200
Hold any raw WFS read to the server's own count.

### bcdata's error text does not carry a WFS failure's cause, so read it from the response
To tell a throttle from any other bcdata failure, record the status off the request itself (wrap `crul:::crul_fetch`), not from the message.

### sf and terra can link different GDALs, so a probe through one says nothing about the other
Check `sf::sf_extSoftVersion()[["GDAL"]]` and `terra::gdal()` before concluding that "GDAL" cannot read something.

### `arrow::write_parquet()` of a geoarrow table is not GeoParquet
Write GeoParquet with GDAL's Parquet driver (`ogr2ogr -f Parquet`), and check the file's schema metadata carries a `geo` key.

### `atan2(0, 0)` is 0, so two points at one place have a bearing of due north
Treat a zero-length step as having no heading: test the step length before taking its azimuth, and return `NA` rather than a bearing when it is 0.

### gdalwarp writes INTO an existing destination and keeps its grid
Delete the output before re-warping to the same path (`unlink(out)` before `sf::gdal_utils("warp", ...)`, or pass `-overwrite`).

### GDAL caches a failed `/vsicurl/` open, so an in-process retry sends no request
Before retrying a `/vsicurl/` read in the same process, set `CPL_VSIL_CURL_NON_CACHED` to the URL's prefix.

### THREDDS NCSS returns one time step unless the request says `temporal=all`
Add `&temporal=all` (or an explicit `time_start`/`time_end`) to every NetCDF Subset Service grid request.

### BC's water rights licence view repeats a row per licensee, so deduplicate before summing quantities
Keep one row per licence, purpose, point of diversion, `QUANTITY_FLAG` and units before summing `QUANTITY` from `WHSE_WATER_MANAGEMENT.WLS_WATER_RIGHTS_LICENCES_SV`.

### QGIS cannot draw Esri Wayback, and a Wayback release date is not a capture date
Fetch Wayback imagery with GDAL or curl into a local raster, choosing the release by its **capture** date (from the release's `metadataLayerUrl`), never by its release date.

### A VRT composites over a source's mask band, so overlapping chips must be clipped with nodata
Clip overlapping rasters bound for one VRT with a nodata value, not a mask band.

### Test HTTP range support by a 206, not by `Accept-Ranges`
Trust a `Range` GET's `206`, not a HEAD's `Accept-Ranges`, and refuse a `200` (the whole object).

### A label slice that ends exactly on a grid edge drops that edge when the stored coordinates drift
Pad a label slice by half a cell (`sel(latitude=slice(60.05, 47.95))`, not `slice(60, 48)`) and assert the cell count of the result before fetching anything.

### `terra::cells(r, lines, touches = FALSE)` gives each line's own cells, so a shared cell can belong to both
Take per-feature cell membership from `terra::cells(r, terra::vect(x), touches = FALSE)`, which returns `ID` and `cell` for exactly the cells `rasterize(touches = FALSE)` burns.

### A Freshwater Atlas main stem's downstream end lies on the receiving river's centreline, not at the confluence
Do not use the `DOWNSTREAM_ROUTE_MEASURE = 0` point of a tributary's main stem as its mouth on the ground.

### `terra::project()` given only a CRS lets GDAL and PROJ choose the grid and the datum step, and their choices move between versions
Pass `terra::project()` a template grid, and between east/north NAD83 CRSs a pinned `pipeline`, when a reprojection must reproduce.

### pystac `Collection.add_item()` rewrites the item's self href and fetches the root over the network
Re-set the item's self href after `add_item()`, and call `collection.set_root(collection)` once its self href is set.

### `pdist::pdist()` loses centimetres at projected coordinates
Subtract a local origin before `pdist::pdist()`: at BC Albers magnitudes it returns 0 for points up to 7 cm apart.

### FWA `upstream_route_measure` misses the next segment's start
Take a segment's top from the next segment's `downstream_route_measure`, and compare measures from different sources within 1 mm.

### FWA main flow is not edge type 1000 alone
Select main flow with `edge_type IN (1000, 1050, 1200, 1250, 1450)`, and test what the layer is for rather than that it is non-empty.

### FWA lookup area follows watershed codes, so side channels get the river's
Never take a side channel's area (edge type 1100, 1150, 1300 or 1350) from `fwa_streams_watersheds_lut`, and check a mouth segment's polygon has its own `wscode_ltree`.

### A relation between FWA watershed codes is not a place
A placement derived from watershed codes needs an independent check before it is trusted: codes say which watersheds are related, not which polygon a segment touches.

### terra: `focal(na.rm = TRUE)` drops NA cells from the vote, so where you fill NA around a filter changes its output
Fill NA with the value you mean (`ifel(is.na(x), 0L, x)`) **before** a `focal()` majority or min/max filter, not after it, whenever those cells should count.

### `terra::plot()` and `plotRGB()` draw at most 500,000 cells, so a large raster's thin features break up
Pass `maxcell = terra::ncell(r)`, or draw with `rasterImage()` at one cell per device pixel, whenever a figure's point is a thin feature.

### lidR's `rasterize_terrain()` masks every cell beyond the points' hull by default, whatever `extrapolate` says
Pass `shape = "bbox"` (or a polygon) to `rasterize_terrain()` when the DTM must cover the whole window.

### A plain difference of two DEMs can hide a half-cell shift between them
Before calling two DEMs the same surface, regress their difference on the reference's gradient, or difference them at each half-cell shift.

### A nodata value written to PNG comes back from magick as alpha
Read a PNG that terra or GDAL wrote with `magick::image_convert(magick::image_read(f), matte = FALSE)`: their nodata becomes a tRNS chunk, which magick reads as alpha.

### An ogr2ogr load's column order depends on whether it was the database's first
Set a loaded table's column order yourself when anything hashes its rows: the first load into a database puts the geometry last, every later one second.

### Headless Chrome's `--screenshot` captures a MapLibre map before it draws
Capture a mapgl or MapLibre page after a real wait (`chromote`, `Sys.sleep(15)`), never with Chrome's `--screenshot --virtual-time-budget`.

### tippecanoe stamps its command line into the file and tiles past an input it cannot open
Run tippecanoe in its own directory with relative names, set `-n` and `-N`, and check each input exists before the call.

# Code Check Conventions
Structured checklist for reviewing diffs before commit.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/code-check.md`; read it before writing or reviewing code in its area. `/code-check` loads it in full.*

## Mechanisms
Fourteen shapes that keep producing bugs.

### A guard that fails toward pass
A check decides whether to do something consequential — cut a tag, run a migration, report a sweep clean.

### A fixture that cannot reach the failure mode
Hand-picked fixtures test the cases you thought of.

### A proxy is not the property
A condition that stands in for the thing you actually want.

### Verification that reads its own output
A check whose reference was produced by the thing it checks cannot disagree with it.

### A guard's scope, escape hatches, and remedies
Every guard grows the things that silently disable it.

### A fix lands in one of two callers that share a harness
Two entry points over one library, two workflows over one action, two scripts sourcing one shell lib.

### Restore the bug and prove the guard fires
A test that stays green against the code it was written to reject is decoration, and reading it will not tell you.

### A shared working tree, and what generators leave in it
A working tree has one checked-out branch.

### A wrapper's exit is not the work
A wrapper reports its own exit.

### Zero-length, empty, and unset are three different things
`paste0(character(0), "x")` is `"x"` — one phantom row from an empty frame.

### The probe is broken before the world is
When an ad-hoc probe reports that long-shipped code is broken, the prior belongs on the probe.

### Written data outlives the fix
Changing the writer changes nothing already written.

### Serialization loses meaning silently
Set `na=` and `null=` explicitly on every writer.

### One fact derived twice
A count taken from one artifact and the things counted produced from another, with a guard comparing the two.

## Rules that stand alone
General, and not an instance of a mechanism above.

### Do not edit files a long test run is reading
- `devtools::test()` (and most runners) load each test file **when they reach it**, not at launch.

### Test a persistent change through its per-process override first
Try a persistent setting's per-process override before changing the setting.

### Adopting Existing Config
When importing config into a canonical location (a legacy `~/.bash_profile` into dotfiles, another project's `settings.json` into soul):

### Test the cold/create path of idempotent code, not just the warm no-op
- Idempotent provisioning has a **cold** path that creates and a **warm** path that finds the artifact present and skips.

### Fetch an expiring credential just before its first use, not at job start
Put the step that fetches short-lived credentials immediately before the first step that uses them.

### Do not write to an artifact a human is testing on
- Handing someone a deployed thing to test (a synced project, a staging database, a preview build) and then pushing changes into it makes two writers for one artifact.

### Percent-encode a URL at construction, not at consumption
- A URL built by string-concatenation from filenames inherits whatever those filenames contain.

### A preview flag is only safe if it previews
- `--dry-run`, `DRY=1`, `--plan` conventionally mean "show me what would happen".

### Bare `y`, `n`, `on`, `off`, `yes`, `no` are booleans in YAML 1.1
- The YAML 1.1 core schema resolves `y`, `Y`, `n`, `N`, `yes`, `no`, `on`, `off`, `true`, `false` (and their case variants) to **booleans**.

### Documentation Staleness
- Moving/renaming scripts: update CLAUDE.md, READMEs, usage comments

### An ordered dispatch makes severity ordering load-bearing, and nothing enforces it
A `CASE`, an `if/elif` chain, or any first-match dispatch that reports a *verdict* carries an unwritten invariant: every serious arm precedes every advisory one.

### A link to a repo-hosted artifact must be *tracked*, not merely present
When the published site **is** the repository (Pages serving `docs/`, or a `raw.githubusercontent.com` URL), "does this file exist" is the wrong predicate.

### An assertion that matches an interpolated value cannot see the claim around it
`expect_error(f(x), "some_column")` looks like it pins the guard.

### A pluralisation marker takes the quantity of whatever was substituted last
`cli`'s `{?a/b}` reads the most recent quantity in the string, and **any** substitution resets it, even a length-1 one the marker is not about.

## Security

### Process Visibility
- Secrets passed as command-line args are visible in `ps aux`

### Secrets in Committed Files
- `.tfvars` must be gitignored (contains tokens, passwords)

### Firewall Defaults
- `0.0.0.0/0` for SSH is world-open — document if intentional

### Credentials
- Passwords with special chars (`'`, `"`, `$`, `!`) break naive shell quoting

### Gitleaks pre-commit hook
Configuration patterns and false-positive handling for the `gitleaks` pre-commit hook:

### "Public bucket" ≠ listable: GetObject vs ListBucket
- A bucket policy granting only `s3:GetObject` on `bucket/*` makes exact-key fetches public but NOT listing.

## Spreadsheets and PDFs

### A stored value is not wrong just because the raw number looks wrong
Before reporting that a spreadsheet value is off by a factor, check the cell's **number format**.

### A `"<>"` criterion counts a formula's `""` as filled
Over a column of formulas, write "has a value" as `"?*"`, never `"<>"`: LibreOffice counts a formula returning `""` as non-empty under `"<>"`.

### Verify PDF links from the annotations, not the extracted text
`pdftotext` returns anchor text, not the href.

### Extracted PDF text carries corrupted glyphs, and a tolerant parser turns them into wrong numbers
Never strip non-digits to clean a number extracted from PDF text.

### Merge PDFs with `qpdf`, and check the merged file
Merge with `qpdf --empty --pages a.pdf b.pdf -- out.pdf`, not `pdfunite`, and run `qpdf --check` on the result.


# NGE Feature Workflow

For non-trivial issue-driven work, follow this checklist. Each step exists for a reason — skipping leads to rework, broken builds, and avoidable bugs that we've hit repeatedly.

## The Sequence

1. **Start with `/planning-init <N>`** — given an issue number, enters plan mode for codebase exploration, presents a phase breakdown for user approval, then scaffolds branch + PWF baseline with the approved phases. One command replaces the manual issue → explore → plan → branch → scaffold dance.
2. **Write robust tests first** — failing tests that reproduce the issue or document the new behavior. Tests are the contract; they fail until the work makes them pass.
3. **Name with intent** — functions, parameters, internal helpers carry the naming style of the package they live in. Look at existing exports as the guide; consistency over cleverness. For files rather than functions — shell scripts and operational R scripts under `scripts/` or `data-raw/` — the standard is the `noun_verb-detail` pattern in `newgraph.md`, noun first.
4. **Examples that run** — every exported function gets a runnable `@examples` block. Pkgdown renders them; CI executes them. An example that doesn't run is documentation rot.
5. **Code-check before it merges** — `/code-check` on the staged diff before each commit, or `/code-check branch` once over the branch before the PR ("When to Skip" below). Catches what tests miss: edge cases, hard-coded paths, unguarded variables, security issues.
6. **Atomic commits** — each commit bundles code change + checkbox flip in `task_plan.md`. The diff and the progress live in the same commit, a tick or review file with no code riding in the next one; `git log -- planning/` tells the full story.
7. **`/planning-archive` when complete** — moves PWF to `archive/YYYY-MM-issue-N-slug/`, creates a fresh `active/`. Then `/gh-pr-push` opens the PR; `/gh-pr-merge` handles the release bookkeeping.

## Where the checkpoints are not

Step 1's plan approval is the authorization for every step after it. Run steps 2–7
through to the **open PR** without stopping to report between phases — the merge in
step 7 is outside the mandate unless the instruction includes it; put the decisions that
genuinely change what gets built at the plan gate, batched, with a recommendation
first; report once when the PR is open. The rule, its boundary (before a plan
exists, a question wants an answer) and its exceptions are `agent-operations.md` §4.

## Re-read origin before you open the PR, not just before you cut the branch

Verifying local is current with origin (`code-check-shell.md`, "Before you *cut* a
branch") protects the branch point. It
says nothing about the build window, which is where a parallel session lands, and both
sessions' pre-flight checks pass.

*4 lines of evidence for this rule are in `conventions/feature-workflow.md`.*

Before opening a PR, and again before merging:

```bash
git fetch -q origin
git log --oneline HEAD..origin/main          # what landed while you worked
git diff origin/main -- DESCRIPTION NEWS.md  # a NEWS bullet you did not write
```

**A release you did not make is the tell**, and usually the only one — the tree is
clean, the branch is healthy, and nothing in git hints that someone solved your problem
an hour ago.

On a collision, do not resolve conflicts file by file. The merge conflict hides the
useful question, which is *which body of work survives*. Ask, then re-land the delta on
top of what shipped; two independent attempts at one problem are usually complementary
rather than redundant, and a mechanical resolution keeps whichever half git preferred.

When main only moved under you, with other work and no duplicate, bring it in with
`git merge origin/main`, not a rebase: `progress.md` and the archive README cite the
branch's commit SHAs, and a rebase rewrites every one they name (2026-10-12).

## Re-read the issue body before the baseline

Re-fetch it and diff against the copy you planned from. An edit made during plan mode
is invisible to a plan built on the first read: in stac_airphoto_bc#47 the body gained
two requirements that way, caught only by the plan review after three phases had landed.

## An issue number you did not file yet is somebody else's

GitHub allocates one sequence across issues **and** PRs, on creation. So a number
written down before the issue exists — a branch name, a code comment, a config header,
a commit trailer — is a reservation nobody honours, and in an active repo it will
eventually name a real issue about something else entirely.

That is the expensive direction. A number pointing at *nothing* is obvious; a number
pointing at a **stranger's issue** resolves, renders as a link, and reads as provenance.
Nothing downstream checks that the issue it names has anything to do with the code
beside it.

*5 lines of evidence for this rule are in `conventions/feature-workflow.md`.*

- **Cite an issue only after it exists.** If the work has no issue and does not warrant
  one, write no number: a comment that explains itself is better than a wrong pointer.
- **Before merging, resolve every issue number the branch introduces** and check the
  title is about this work — one call, and it is the only thing that separates a good
  citation from a plausible one:

  ```bash
  git diff --stat origin/main...HEAD >/dev/null   # three-dot: the branch's own changes
  git diff origin/main...HEAD | grep -oE '(^\+.*)(rtj|rfp|gq|soul|link)#[0-9]+' \
    | grep -oE '[a-z_]+#[0-9]+' | sort -u
  # then, per hit:
  gh issue view <N> --repo NewGraphEnvironment/<repo> --json title -q .title
  ```

- **Name the branch for the work when there is no issue** (`<client>-<area>-<year>`), and
  rename it once one exists — `git branch -m` before the first push costs nothing.

Sibling of the section above: both are parallel sessions moving underneath work that
looked settled when it started.

## The version lives in one place

Do not restate the current version in `README.md` or `CLAUDE.md` prose. A version
string typed into prose drifts from the moment it is written — the release step
maintains `DESCRIPTION` and `NEWS.md`, and one report repo's
`CLAUDE.md` was found eight minor versions behind, its `README.md` one behind, with both
canonical files correct. Link to `NEWS.md` instead. Where a claim genuinely must stay in
prose, `/gh-pr-merge` step 7 greps for the previous version string outside the two
canonical files and updates the prose restatements it finds, reporting each.

## When to Skip

The skip covers the **workflow**, never the **review**. Two questions, answered separately:

- **PWF, branch, archive: decided by size.** For one-line fixes, version-bump-only PRs, or
  small documentation edits, the scaffolding is overhead. Use judgment. The threshold is
  roughly: **multi-step issue, multi-file change, or anything that requires scoping** →
  use the workflow.
- **`/code-check`: not decided by size.** Every change to something that runs or is
  loaded as instructions (code, a script, a skill, a convention, config) is reviewed
  before it merges, however short it is. For a lone commit that means before the commit.
  On a PWF branch it means once over the branch's diff (`/code-check branch`), with the
  same three-round floor. Size does not predict whether a review finds something; where
  the change lands does, and a one-line edit to something every repo loads is still a
  one-line edit to something every repo loads.

Three things are exempt, each for a stated reason:

- **Whitespace, and spelling inside a single word.** Changing a word changes what a rule
  says, and one batch's wrong claims each read correctly on their own.
- **Commits a skill writes itself and gates mechanically**: `/gh-pr-merge`'s release
  bookkeeping, CLAUDE.md syncs, `CITATION.cff` refreshes.
- **Unattended skills' capture commits**: `/compact-prep` step 2's, which can carry code,
  and `/claude-memory-audit`'s `CLAUDE.md` and `research/` writes. Not covered, as each
  reaches one repo; a soul `skills/` commit on `main` is the open exception. Convention
  appends get one reviewer instead, held on a finding.

The review is the cheap half. Scaffolding costs a plan, a branch and an archive; a review
costs a few reviewer agents, and its three-round floor stays, because small edits are
exactly where its findings have come from.

*7 lines of evidence for this rule are in `conventions/feature-workflow.md`.*

## Skills That Slot In

- `/planning-init <N>` — start
- `/planning-update` — sync checkboxes mid-session
- `/code-check` — before each commit, or once over the branch (`/code-check branch`)
- `/planning-archive` — when issue closes
- `/gh-pr-push` — open the PR
- `/gh-pr-merge` — merge with release bookkeeping

## Issue bodies get edited, not appended

When work changes what an issue should say, **edit the body**. Don't add a
comment that corrects it, and retitle when the scope moves.

**Why:** an issue is read as a spec by whoever picks it up. A body saying one
thing with a comment three screens down saying the opposite costs the reader the
reconciliation, every time.

**How to apply:** `gh issue view N --json body -q .body` into a file, revise,
`gh issue edit N --body-file`. Name what changed and why when the correction is
load-bearing — the goal is a body that reads correctly top to bottom, not an
erasure of history (a public scrub names neither, below). Comments are for genuine commentary: a merge notice, a
cross-repo pointer, a question. Applies to PR bodies too. Commit messages are
immutable history and are never rewritten this way.

**The failure mode that keeps recurring: research findings feel like
commentary.** They are not — they are the spec. If a finding changes what
someone would *build*, it belongs in the body, with the durable version in
`research/` and the body linking to it. What `research/` holds, how a file is
named and what its header carries is `planning.md`, "`research/` — what is
known, outliving the issue that found it".

**Bodies drift at the moment work finishes, not while it is in flight.** Four
instances in a single day of rfp work, all of the same shape — the code learned
something and the issue did not:

| drift | what a reader saw |
|---|---|
| premise disproved by measurement | an issue arguing for a fix that was no longer needed |
| a conclusion asserted in the body but never landed in code | body and tree contradicting each other |
| the shape of the work moved during exploration | a spec describing a design nobody built |
| a decision made and shipped, body still listing options A–D | "decision needed" on a decision a year old |

Vigilance does not catch this, because the drift happens exactly when attention
moves to the merge. `/gh-pr-merge` reconciles at that moment — see its step 3b.

## Work owed between two open issues stays in both bodies

A task whichever PR merges second must do stays in both issue bodies until it is done, and
the merge that does it ticks both copies. Never write "moved to #M": a move bets on a merge
order nobody has decided. `/gh-pr-merge` 3b re-reads the other issue before writing a pointer to it.

*4 lines of evidence for this rule are in `conventions/feature-workflow.md`.*

## Public-repo text describes the package, and points nowhere private

In a public repo, issues, PRs, comments, commit messages, NEWS and roxygen describe
behaviour **in terms of the package's own inputs and conditions**. Our machines, tunnels,
ports, local env files and private repos stay out, with the two exceptions below. Check
where the text lands before you draft it, naming the destination: with no argument, `gh`
reports the repo the session stands in, which reads private when you file from a private
repo into a public one. A `pre-public` repo (`.claude/visibility`) is held to it from its
first commit.

```bash
gh repo view <owner>/<repo> --json nameWithOwner,visibility --jq '"\(.nameWithOwner): \(.visibility)"'
```

**Why:** a public package is a tool for anyone who installs it. "On our dev box the
tunnel on port N is down" tells an outside reader nothing about the package, and it
publishes our setup. A link to a private repo 404s for everyone outside the
organisation, and it names internal work as it does so.

**How to apply:**

- **Restate an infrastructure-only repro as its general condition.** "Credentials are
  set and the server is unreachable, so the test errors instead of skipping" is the bug.
  Which host it happened on is not. Propose a general mechanism, such as gating on a
  reachable connection, not a workaround for one setup.
- **Host names, tunnels, ports and local env files** (`~/.Renviron` and its like) stay in
  private repos or machine-local notes. A public repo's `planning/` is committed, so it
  is public too. One exception: where the machine is the subject of a measurement, such
  as a benchmark between hosts or a run log named for the host that produced it, its
  label stays. The setup around it still goes.
- **No links to private repos, and no `owner/private-repo#N`, not even as provenance.**
  Describe the dependency in words ("work on a downstream estimate is in progress"), or
  leave it out.
- **One exception: the R&D tracking cross-reference.** `/gh-pr-push` writes it into PR
  bodies, resolved from the tracking issues' titles. It stays: it is deliberate claim
  tagging, and the only private pointer this rule allows.
- **Say what is built and where it goes, never why work is kept private or when it opens:**
  licence questions about others' data, those reasons and plans to open it stay in private records.
- **Name the work, not a campaign** ("habitat map", not "publish").
- **Write about another project's work as its maintainer would read it:** what we do with it,
  never a review of their licence or choices.
- **A scrub's public trace is neutral:** its commit, PR, issue, NEWS and `planning/` describe
  the change ("tighten descriptions"), never what was removed or why.
- **A scrub covers the surfaces you were editing; re-grep the others before merging.** The
  issue body is drafted at plan time and the code later, so scrubbing the tree and the PR
  body leaves the body untouched. `/gh-pr-merge` step 3b is the moment to grep it, then
  read it for the bare names a grep misses. It also refuses a branch whose diff adds a
  private repo's URL, `name#N` or, for the names on its bare list, the bare name to tracked
  files (`private_refs.sh`).
- **A leaked body is recreated, not edited: GitHub shows its edit history to anyone.** A fresh
  issue with no discussion is deleted (`gh issue delete`, admin) and refiled clean, the private
  side in a private-repo issue. Where the number must stay, edit it, then delete each older
  revision in the web UI (the "edited" menu); the API cannot. GraphQL `userContentEdits` lists
  the revisions. A leaked title stays in its `RenamedTitleEvent`, so only deleting the issue
  removes it. A private repo flipping public meets this for every body at once, before the flip.
- **A public repo's `CLAUDE.md` is contributor text, and it is still public.** Package-level
  setup, such as which env vars the connection helper reads and how live tests skip, stays.
  Our host topology does not: which machine runs what, cross-host ssh recipes, tunnel ports.
  Write those as a generic example, or keep them in machine-local memory. The
  conventions synced below the marker are generated, so fix a private reference in them
  at their source, never in place; soul's `check_public_render.sh` fails on one there.

This is the public-repo half of the rule that keeps project and client identifiers out of
public text. Both apply wherever the destination is public, whichever repo the session is
running in.

*29 lines of evidence for this rule are in `conventions/feature-workflow.md`.*


# LLM Behavioral Guidelines

<!-- Source: https://github.com/forrestchang/andrej-karpathy-skills/main/CLAUDE.md -->
<!-- Last synced: 2026-02-06 -->
<!-- These principles are hardcoded locally. We do not curl at deploy time. -->
<!-- Periodically check the source for meaningful updates. -->
<!-- Only the upstream guidelines live here. NGE's own operating rules, once sections 5-8 of this file, are in agent-operations.md. -->

Behavioral guidelines to reduce common LLM coding mistakes. Merge with project-specific instructions as needed.

**Tradeoff:** These guidelines bias toward caution over speed. For trivial tasks, use judgment.

## 1. Think Before Coding

**Don't assume. Don't hide confusion. Surface tradeoffs.**

Before implementing:
- State your assumptions explicitly. If uncertain, ask.
- If multiple interpretations exist, present them - don't pick silently.
- If a simpler approach exists, say so. Push back when warranted.
- If something is unclear, stop. Name what's confusing. Ask.

## 2. Simplicity First

**Minimum code that solves the problem. Nothing speculative.**

- No features beyond what was asked.
- No abstractions for single-use code.
- No "flexibility" or "configurability" that wasn't requested.
- No error handling for impossible scenarios.
- If you write 200 lines and it could be 50, rewrite it.

Ask yourself: "Would a senior engineer say this is overcomplicated?" If yes, simplify.

## 3. Surgical Changes

**Touch only what you must. Clean up only your own mess.**

When editing existing code:
- Don't "improve" adjacent code, comments, or formatting.
- Don't refactor things that aren't broken.
- Match existing style, even if you'd do it differently.
- If you notice unrelated dead code, mention it - don't delete it.

When your changes create orphans:
- Remove imports/variables/functions that YOUR changes made unused.
- Don't remove pre-existing dead code unless asked.

The test: Every changed line should trace directly to the user's request.

## 4. Goal-Driven Execution

**Define success criteria. Loop until verified.**

Transform tasks into verifiable goals:
- "Add validation" → "Write tests for invalid inputs, then make them pass"
- "Fix the bug" → "Write a test that reproduces it, then make it pass"
- "Refactor X" → "Ensure tests pass before and after"

For multi-step tasks, state a brief plan:
```
1. [Step] → verify: [check]
2. [Step] → verify: [check]
3. [Step] → verify: [check]
```

Strong success criteria let you loop independently. Weak criteria ("make it work") require constant clarification.

---

**These guidelines are working if:** fewer unnecessary changes in diffs, fewer rewrites due to overcomplication, and clarifying questions come before implementation rather than after mistakes.


# Planning Conventions

How Claude manages structured planning for complex tasks using planning-with-files (PWF).

## When to Plan

Use PWF when a task has multiple phases, requires research, or involves more than ~5 tool calls. Triggers:
- User says "let's plan this", "plan mode", "use planning", or invokes `/planning-init`
- Complex issue work begins (multi-step, uncertain approach)
- Claude judges the task warrants structured tracking

Skip planning for single-file edits, quick fixes, or tasks with obvious next steps.

## The Workflow

1. **Explore first** — Enter plan mode (read-only). Read code, trace paths, understand the problem before proposing anything. When the work codifies a pattern that already exists in multiple places (reference implementations across repos), read **every** reference in full, not just the canonical one — variation across references surfaces patches before v0.1 instead of as churn later. Don't substitute Explore-agent summaries for direct reads; agents sometimes report existing files as absent.
2. **Plan to files** — Write the plan into 3 files in `planning/active/`:
   - `task_plan.md` — Phases with checkbox tasks
   - `findings.md` — Research, discoveries, technical analysis
   - `progress.md` — One entry per phase, with commit refs
3. **Plan-review with the Plan agent — concurrently, not as a gate** — Once `task_plan.md` is scaffolded, spawn the Plan subagent (`Agent({subagent_type: "Plan", prompt: "..."}`) and ask it to critically review the task_plan against the issue body + actual codebase. Categorize findings as Blocker / Gap / Ordering / Assumption / Scope / Acceptance. The agent reads files fresh — it catches what you miss when you've been thinking about the design too long.

   **Do not wait for it.** Spawn, then start the lowest-risk phase. Background agents have repeatedly returned late — in one case after the entire issue had shipped — so treating the review as a precondition stalls the work for as long as the agent takes (see `agent-operations.md` §2). Fold findings in whenever they land: pre-baseline they edit the plan; mid-implementation they become follow-up commits — unless the finding is a stored-data fork of the kind `agent-operations.md` §4 reserves for the user. If you genuinely cannot proceed without the result, run it with `run_in_background: false` so the blocking is explicit.

   **On a plain park the review runs at the resume, beside Phase 1.** Keep it a review of the plan: read it against the issue, its comments and the code it names. One cheap probe (a grep, a listing) may settle a design fork; anything more becomes a checkbox in the phase that measures it.

   Verify before acting, in both directions. Findings have been confidently wrong (a "BLOCKER" disproved by a 30-second probe) and confidently right about things nobody suspected. Reproduce the claim first.

   **"Both directions" includes the reviewer's conclusions, not just its findings.**
   A review is wrong in the *alarming* direction loudly — a BLOCKER you probe and
   disprove costs one round-trip. It is wrong in the *reassuring* direction
   silently, because nothing prompts you to check a sentence telling you that you
   are finished. Treat *"this is now terminal / complete /
   definitional"* as a claim with an author, exactly like an issue asserting a
   question can only be answered by testing.

   **Spawn review agents UNNAMED.** A named spawn becomes a *teammate* that goes **idle** rather than completing, so its report never arrives on its own; pass `name` only for a collaborator you will keep messaging, and shut it down when done.

   **Get the findings into a file — but check who is doing the writing.** Message delivery can fail silently, by idle pings with no content or by routing to another session. From this side an idle ping is indistinguishable from an agent that had nothing to say, so the loss is invisible. A file (`planning/active/review-<N>.md`) survives routing, survives the agent exiting, and is greppable later. One path per **spawn**: a replacement gets its own, because the original may still deliver into the one it was given, and a missing file reads as a lost review only after the completion notification or the deadline in `agent-operations.md` §2, "Don't trust status".

   **The `Plan` and `Explore` agent types have no Write tool, so they cannot write that file.** Asked to, they return the review as reply text instead. So:

   - **Read-only agent** (`Plan`, `Explore`): ask for the findings **in the reply**, then write them to `planning/active/review-<N>.md` yourself. The file is still the deliverable; you are just the one creating it.
   - **Agent type that can write**: put the file-path instruction in the first prompt, not as a follow-up.

   **A reviewer asked to prove a guard fires will patch your working tree, and that races
   your own test runs.** "Restore the defect and watch it go red" is the right instruction
   (`code-check.md`), and a subagent given it edits the same files the parent is testing.
   From the parent's side the result is a test run that reports failures belonging to
   nobody's code — the reviewer's planted defect, caught mid-flight. Tell reviewers to work
   in a copy (`git worktree add --detach <tmp> <ref>` or `git clone`, never `cp -r` of a
   checkout whose `.git` is a file) and say so in the prompt; they honour it
   when asked. Then snapshot the files you care about and `cmp` them before **and after**
   every run whose result you intend to act on, so "the tree was intact for this
   measurement" is a fact rather than an assumption. Same hazard as a mid-flight edit in
   `agent-operations.md` §1, arriving from an agent instead of from you.

   **A copy protects the files, not where a script writes or the CPU.** A copied script
   still writes where its paths point (an absolute path from anywhere; a relative one or
   `here::here()` when it runs from the repo), so name each output variable to redirect and have the reviewer confirm the
   substitution matched before it runs. And time nothing while a reviewer is probing: start
   a benchmark after its completion notification, or tell it to read and not run code.

   **Review the fixes, not just the code.** The second pass is where the value concentrates, because a fix written under a wrong assumption reproduces the same defect. **Convergence is the signal to stop, not a fixed number of rounds.**

   Convergence is measured, not felt — a quiet round and an exhausted reviewer look
   identical, and a reviewer saying you have converged is a claim. End on a **mechanical
   enumeration of the candidate set showing nothing sits above its source of truth**
   (`code-check.md`, "A guard's scope, escape hatches, and remedies"), a mutation table for
   the guards a fix introduced. `/code-check` treats three rounds as the floor and keeps
   going while a round finds a defect inside the previous fix. In prose, where each round
   rewords the last fix, cut back to the verified claims and end on a claim-by-evidence list.

   Ask for the **mechanism**, not more instances, such as an invariant enforced by two lists happening to agree.

   The thing reviewers catch that self-probing does not is **interop**. Ask the consumer.

*43 lines of evidence for this rule are in `conventions/planning.md`.*

4. **Lock naming before the baseline** — If naming feedback surfaces during planning (legacy filename, inconsistency with an existing file family), fold the rename into the convention + task_plan BEFORE the baseline commit, not as a follow-up. Pre-baseline it's free; retrofitting after implementation cascades.
5. **Commit the plan** — After Plan-agent review + fixes. This is the baseline.
6. **Work in atomic commits** — Each commit bundles code changes WITH their checkbox flips; bookkeeping rides with a neighbour (Atomic Commits, below).
7. **Code check before commit** — Run `/code-check` on staged diffs before committing, or once over the branch with `/code-check branch` before the PR (`feature-workflow.md`, "When to Skip"). Per commit, don't mark a task done until its diff passes review. In branch mode each commit still carries its own checkbox flip (Atomic Commits, below), the Validation box for `/code-check` is the one that waits for the branch review, and its fixes land as follow-up commits.
8. **Archive when complete** — Move `planning/active/` to `planning/archive/` via `/planning-archive`. Write a README.md in the archive directory with a one-paragraph outcome summary and closing commit/PR ref — future sessions scan these to catch up fast. Where the work produced measurements, that README is also the evidence record; see below.

## The archive README is the measurement record

Debugging and benchmarking sessions are systematic investigation: a stated unknown, an
experiment, a number, a conclusion, and usually two or three informative dead ends. That
is SRED evidence, and it scatters — into PR bodies, issue comments, and log files whose
names encode a timestamp and nothing else. In six months the chain *we did not know X,
we measured Y, therefore Z* survives only in a chat transcript.

**The archive README is where that chain lives.** Not a separate run record: the PWF
triple already holds every part of it — the question in `task_plan.md`'s frame, the
method in `progress.md`, the numbers in `findings.md`, the dead ends in its "Errors
Encountered" table. A second document would restate all of it and be half-populated.
The README is the index over them.

So an archive README for work that produced measurements carries two more sections:

```markdown
## Measurement

<host-a> 0.0391 vs <host-b> 0.0872 min/1k segments — hosts are 2.23x apart.
Moved the provincial estimate 5.0 h -> 4.3 h and changed how work packs across machines.

## Evidence

`data-raw/logs/study_area_run/20260831_19*` — four spins, one defect each.
```

Three rules on those sections:

- **Numbers carry units, and say what changed because of them.** A measurement nobody
  acted on is still worth recording if it turned an assumption into a number — say that
  too. "Confirmed the expected" is a real outcome.
- **Cite a prefix or glob, never a file list.** A list rots the moment a run is re-run;
  a prefix survives. This is why campaign subdirectories exist (`newgraph.md`, "Which
  logs to commit").
- **Keep the wrong turns.** A diagnosis made, retracted on a bad inference, then
  confirmed by measurement *is* the evidence of systematic investigation. Sanitising it
  into a tidy conclusion destroys exactly what makes the record worth keeping.

**The case this does not cover.** Measurement that predates an issue has no PWF to
attach to — `/planning-init` takes an issue number, and exploratory runs often *produce*
the issues rather than follow them. That measurement belongs in the issue or PR it
spawned, with the log directory's own README as the index. Do not build a third system
to close this gap. The *finding* it settles goes where every settled finding goes —
`research/`, next section — which is not a third record of the run but the one place its
verdict is kept current.

## `research/` — what is known, outliving the issue that found it

Three homes, one job each: **the PWF archive is the story, committed logs are the
measurements, `research/` is the durable verdict**.
A research file holds what is now *known*: a
settled method, a measured fact about an external system, a search that established an
absence — so that someone picking the work up months later does not re-derive it.
`planning/archive/<issue>/` holds what was *done*, in order, for one issue, and is rarely
opened by anyone who never saw that issue. The research file is the one they will look for.

What does **not** go there: a work log; a run record (Run / Hardware / Software /
Configuration blocks — that is the archive README's `Measurement` and `Evidence`, above);
the raw numbers (committed logs). A living document revised as knowledge moves is the shape
that moves the state of knowledge; a dated run record duplicates the archive.

*8 lines of evidence for this rule are in `conventions/planning.md`.*

### One topic file, revised in place — git is the version record

`research/<topic>.md`, noun-first, **no date in the filename**. A finding revises the statement
it changes and deletes what it supersedes ("until #N, X" only where a reader needs it), adding
no dated sibling and no section per issue. soul's `research_check.sh` flags a file grown into a log
or gone stale; `/backlog-sweep` proposes the fix.
`git log --follow research/<topic>.md` is the dated history, the archive README it cites
is the *why*, and the logs are the numbers — everything an R&D claim needs, with no second
copy of any of it.

Existing dated files — `20260711_…`, `…_2026_05_25.md` — are **not renamed**. They are
cited by path from `CLAUDE.md` files and from other conventions (`bookdown.md`,
`agent-operations.md` §3), and a rename breaks the citation the way it breaks log evidence
(`newgraph.md`, "Which logs to commit"). Convergence is forward-only, and the README says
when.

### The header is the provenance, in prose

No research file in any repo carries YAML frontmatter and nothing consumes it, so
provenance is one line under the H1. floodplains' is the shape to adapt — it already carries
the date and the issues, and names its log prefix in the body:

```markdown
**Date opened:** 2026-07-11 · **Issue:** #8 · **drift:** 0.6.0 (`dft_stac_fetch(tile_size=)`,
drift#36) · **Status:** OPEN — design set, runs pending.
```

Three things the line must carry — `**Verified:** <date> · **Issues:** … · **Produced by:** …`
is the minimal form:

- **When it was last true.** The file's date, and a section-level date wherever one
  section is re-verified alone. A research file whose numbers cannot be re-derived ages
  into folklore, and one that states a scope or a quantity drifts silently when the code
  moves (`agent-operations.md` §3, "Documents
  that share an ancestor corroborate nothing"). When code changes a behaviour a research
  file describes, grep `research/` for the sentence; a rebuild or a data-release bump needs the same grep, for the old values. One header date over a whole file overstates what was re-read: date each section or measurement, and a claim about a live source carries its read date. Merging prose drops the qualifier its heading carried, so test each unqualified sentence's figure against every referent now in scope. Files written before 2026-09-06 gain
  the line when next revised.
- **What produced it.** The script path or log prefix for a measurement; the source list or
  reference-manager collection for a literature review. Never a number without its producer.
- **Which issues it came from and which it spawned.** The issue body links the research
  file (`feature-workflow.md`, "Issue bodies get edited, not appended"); the research file
  names its issues; and an archive README whose `Measurement` was distilled into a research
  file links it. Both ways, every time — one direction leaves the other end unfindable.

### The directory carries a README

An index: one row per file, what it covers — rfp's is the model. Where other repos hold
related work, a "Related work" list of links. Where two naming patterns coexist, the
cutover line in the form `newgraph.md` uses for logs:

```markdown
Naming: `<topic>.md`, revised in place, from 2026-09-06.
Files dated before that carry a `yyyymmdd_` prefix; they are not being renamed.
```

The README is the index. `CLAUDE.md` links the README once and cites an individual file
only where a rule depends on it.

### R packages and public repos

`research/` is top-level and excluded from the tarball: `^research$` in `.Rbuildignore`
(`code-check-r.md`, "`R CMD build` ships every top-level directory not in
`.Rbuildignore`"). Not `inst/notes/` or `inst/research/`, which ship inside the installed
package; the packages carrying those (2026-09-06) migrate by issue, forward-only. In a package, `research/` is also where durable reference notes go, because
`docs/` belongs to pkgdown and `inst/` ships. And a public tool repo's `research/` is
public: report findings from internal work aggregated, never by the names of who it was for.

## Atomic Commits (Critical)

A commit that completes a planned task carries its code and its checkbox flip in `task_plan.md`,
so `git log -- planning/` tells the full story. Bookkeeping rides with a neighbour: a box ticked
with no code goes in the next code commit or the archive, a review round's file in the commit
fixing its findings (after a clean round, the next commit). Only the baseline, the archive,
`/compact-prep`'s session entry and `/planning-update` commit alone. `progress.md` gets one entry
per phase.

## File Formats

### task_plan.md

Phases with checkboxes. This is the core tracking file.

```markdown
# Task: <issue title> (#<N>)

<issue body — Problem section if present, otherwise first paragraph>

## Phase 1: [Name]
- [ ] Task description
- [ ] Another task

## Phase 2: [Name]
- [ ] Task description
```

Mark tasks done as they're completed: `- [x] Task description`

### findings.md

Append-only research log. Discoveries, technical analysis, things learned.

```markdown
# Findings

## [Topic]
[What was found, with source/date]

## Errors Encountered

| Error | Resolution |
|-------|------------|
```

### progress.md

One entry per phase, with commit references.

```markdown
# Progress

## Phase N, YYYY-MM-DD
- Completed: [items]
- Commits: [refs]
- Next: [items]
```

<!-- The Reboot Test and the error ledger below are adapted from -->
<!-- OthmanAdi/planning-with-files (MIT). Soul does not install or invoke that -->
<!-- plugin — the useful parts are carried here as text. Adapted 2026-08-26. -->
<!-- Same precedent as the attribution header in karpathy.md. -->

## The Reboot Test

The planning files exist so the work survives an interruption. Whether they
actually do is checkable: at any point mid-task, these five questions must be
answerable from the files alone, without the conversation.

| Question | Answer source |
|----------|---------------|
| Where am I? | Current phase in `task_plan.md` |
| Where am I going? | Remaining phases in `task_plan.md` |
| What's the goal? | The `# Task: <title> (#N)` frame and problem statement at the top of `task_plan.md` |
| What have I learned? | `findings.md` |
| What have I done? | `progress.md` |

If an answer lives only in the session, **write it down and commit it**. Written
is not sufficient: an uncommitted `findings.md` does not move between machines,
and a repo whose `planning/` is gitignored accepts `git add planning/` with exit
0 while tracking nothing — see Directory Structure below.

This is the operational check for the rule that every interruption should be a
resume point: a session death, sleep, or machine swap should cost a re-run at
most, never lost context. That rule states the goal; this tests it.

Run it before any long wait, before compaction, and before switching machines —
the moments that take a session without warning. `/compact-prep` and
`/planning-update` are where it gets run; this section is what it asks.

## Directory Structure

```
planning/
  active/          <- Current work (3 PWF files)
  archive/         <- Completed issues
    YYYY-MM-issue-N-slug/
```

If `planning/` doesn't exist in the repo, run `/planning-init` first.

**`planning/active/` must be tracked, not gitignored.** The atomic-commit rule
above requires each commit to carry its own checkbox flip in `task_plan.md`; an
ignored `active/` drops it silently, so `git log -- planning/` shows archives
appearing fully-formed with no history behind them. In-flight PWF also stops
surviving a move between machines.

The failure is quiet in both directions. `git add planning/` reports nothing and
exits 0 on an ignored path, and files tracked *before* the rule existed keep
being tracked — including through a `git mv` into the ignored directory. So a
repo can look like it is working right up until the first genuinely new PWF file,
which simply never appears in a commit.

Check rather than assume:

```bash
git check-ignore -v planning/active/task_plan.md   # expect no output
```

*3 lines of evidence for this rule are in `conventions/planning.md`.*

## When Something Keeps Failing

Before a second attempt, name the failure class. A **deterministic** failure
returns the same result to the same inputs, so re-running unchanged only spends a
turn — change the inputs or change the approach. A **transient** failure
(network, a provider read, a rate limit, a resource still settling) is the case
where a re-run *is* the attempt: `code-check-infra.md` prescribes exactly that for a
tofu plan that falsely reports a resource deleted. The rule is not "never retry";
it is never retry unchanged while expecting a different answer.

Escalate rather than iterate once the approach itself is in question. Report what
was tried and the exact error, and hand over the commands to run — the user is
assumed to be away, so a question answerable from a phone beats a retry loop they
cannot see. Escalating is not stopping: commit the current state, then move to
the lowest-risk independent part of the plan while the question is outstanding.

Two classes escalate immediately rather than after retries, because further
attempts make them worse:

- **A clamped session.** Once a live credential has been read, later
  system-mutating commands are refused regardless of route — seven consecutive
  refusals across unrelated routes is the documented case (`newgraph.md`,
  "Reading a secret clamps the rest of the session"). Trying more phrasings is
  the failure mode, not the remedy, and `/permissions` does not clear it.
- **Rate limits.** Retrying extends the block (`ci-monitoring.md`).

### Log the errors that cost a retry

An error that took more than one attempt to get past goes in `findings.md`, so
one task does not hit the same wall twice:

```markdown
## Errors Encountered

| Error | Resolution |
|-------|------------|
| `fatal: Unimplemented pathspec magic '_'` | Long-form `:(exclude)path` |
```

That row is also what graduation looks like: it began as one task's blocker and
now lives in `code-check-shell.md` as a general rule about pathspec magic. Most rows
never make that trip and should not — the ledger's job is to stop one task
repeating itself.

When a failure does generalize, it graduates to the convention that owns its
class: the `code-check*.md` family for a bug class in a diff — `code-check.md` for a
mechanism, `-shell`, `-r`, `-python`, `-spatial` or `-infra` for a tool quirk — `ci-monitoring.md` for CI
behaviour, the domain convention otherwise.

## Skills

| Skill | When to use |
|-------|-------------|
| `/planning-init` | First time in a repo — creates directory structure |
| `/planning-update` | Mid-session — sync checkboxes and progress |
| `/planning-archive` | Issue complete — archive and create fresh active/ |

# Provenance
How an output says what made it and what came out, and how a rebuild is judged against it.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/provenance.md`; read it before writing or reviewing code in its area.*

### One receipt per output, in one shape: output, recipe, result, context
Once the receipt writer for its language ships (rule 4), write one `receipt.json` per output, replacing a `manifest.json` or `provenance.json` when the writer is next touched; until then, write the repo's current format and map its names (rule 10).

### Keep what changes on every rebuild out of the output's bytes
Write time, host and run id beside an output, never inside it, and pin what a format would stamp (GeoPackage `last_change`, layer order), so one recipe writes the same bytes: in new outputs, and in a writer when it is next touched.

### A recipe identity and a result identity; the machine is context
Hash code, config, seed and each input's **recipe** identity into one recipe hash (a receipt's `recipe_id`); never fold an input's result into it, and never let the host or toolchain into either identity, nor the host into a record that is published.

### crate holds the contract; each language implements it once against its test vectors
Write receipts through crate's contract (schema, RFC 8785 `recipe_id`, table fingerprint, test vectors): R packages call `crt_receipt_write()`, Python `stacs.receipt`, and any other writer passes the same vectors.

### Compare two records to one of three verdicts, and name the side that differed
Compare a rebuild with its reference copy and report `identical` (same recipe, same result), `equivalent` (same recipe, result within the declared tolerance) or `different` (another recipe, or past the tolerance), naming which of recipe or result differed and where.

### Declare tolerances per output, beside the code that writes it
State each output's tolerance where its writer lives: exact for a table of counts, a rounding for a floating sum, a declared spread or an invariant ("the same pick and region") for a model fitted with random draws.

### A published output keeps its result and record as the reference copy
Keep what is published, its bytes and its record, as the reference copy in the bucket; anything not published is rebuilt from its recipe and compared to that copy, never assumed equal.

### Read a record to report a difference; refuse only on integrity or same-operation parity
Read a provenance record to **report** what differs; refuse on one only when bytes received differ from what the sender listed, two parties in one operation must hold the same bytes now, or the record is older than its input.

### A per-field register says what a difference in each field does
Keep a register, one row per record field, saying whether a difference refuses, warns or is recorded, make it the comparison's input rather than a description of it, and test it with two records that differ in one field each.

### Map existing names to the shared keys and to STAC's; converge forward-only
Map each existing field name to its key in the receipt and, on a catalogue, to STAC's own (`file:checksum`, `file:size`, `processing:software`, `processing:datetime`), and rename only when the writer moves to a receipt (rule 1).

# Python Conventions
How New Graph Environment repos declare and run Python, the sibling of `r-packages.md`.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/python.md`; read it before writing or reviewing code in its area.*

### Declare dependencies in `pyproject.toml` and commit `uv.lock`
A repo whose Python is a package, or whose scripts import a shared module of the repo's own, declares its dependencies in `pyproject.toml`, commits the `uv.lock` that `uv lock` writes, runs through `uv run`, and adds no `environment.yml`.

### A loose script carries its dependencies inline
A standalone script that imports no module of the repo's own declares its third-party imports in PEP 723 inline metadata and runs with `uv run --script`; one that imports only the standard library needs none.

### Two exceptions, each named in the repo's `CLAUDE.md`
Conda stays where a conda-forge binary that has no wheel is load-bearing, and PyQGIS scripts declare nothing, because QGIS's own interpreter runs them.

### Never `conda run -n` an environment the repo does not declare
A script that runs `conda run -n <env>` against an environment declared in no file of its own repo cannot run from a fresh clone, so declare the dependencies here instead.

# Writing a README
A README tells a stranger what a package is, why it is worth their time, and how to try it, in that order and in the fewest words that stay true.

*Index only: each rule's heading and first sentence. The full text is soul's `conventions/readme.md`; read it before writing or reviewing code in its area.*

### Open with what the package is and why it is valuable, not with a list of features
Open with one to three sentences on what the package is, what data it works on, and why that is valuable, naming the conservation or restoration decision it informs where there is one.

### Write the tagline, the description field, the GitHub About and the opening together
Change the README tagline, the DESCRIPTION `Title` (or pyproject `description`) and the GitHub About text together so they say the same thing, and keep the `Description` field and the README opening in step.

### Show a little code and its real output, a figure of real output, or both
Show the package working instead of listing what it can do: a figure of real output where it is spatial or visual, a short example with its real printed output, or both.

### Describe nothing that is not fully built
Leave out every capability that has not shipped, including partly built ones and those framed as a target, a next iteration or a roadmap; add each one when it ships.

### Check each claim against the code path a run takes
Before publishing a README sentence, find the code path a real run takes for it, and check that each "every", "each", "both" or plural holds for every member of its set.

### Sections run in a fixed order
Order a README as: name, hex sticker, a lifecycle badge while unstable, and tagline; the opening; the figure; Installation; the example; Learn more; Ecosystem; Data and methods it builds on; Citation, License and NOTICE.

### State development status with a lifecycle badge, not a warning in the prose
Mark an unstable installable package with a lifecycle badge under the title, and after the install command say that functions change between releases, link NEWS, and show how to pin one.

### A README figure of output is made by committed code
Make every README figure of the package's output from a committed script that runs on real data, check it at its published width, give it alt text and a short caption saying what it shows, and style a map through gq.

### Leave out what another file already keeps
Leave out roadmaps, changelogs, function tables, version strings in prose, counts of published things, and internal hosts or private repos, because each is kept elsewhere and goes stale in a README.
