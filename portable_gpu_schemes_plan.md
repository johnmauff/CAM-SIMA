# Plan: GPU-enabled schemes that run without a GPU-enabled cap

Status: planned 2026-12-17; stages 1-3 done for convection_permitting, cam4 and cam5
(2026-12-18, not yet built or run). cam7 (CLUBB) not covered.

## Goal

A GPU-enabled (OpenACC) scheme must run correctly with any CCPP cap: the
xdsl_ccpp GPU cap (device-resident data, fast) or a cap with no directives
(capgen-v1, or xdsl_ccpp without `--directive acc`), where each scheme copies
its own data. xdsl_ccpp then only makes the schemes faster; it is not
required to run them, and the schemes stay portable.

Measurement target: the mpascp_wet perf run with `nocapacc`
(`XDSL_CCPP_CAP_DIRECTIVES=FALSE`), against perf89n4 (same run with the
xdsl_ccpp GPU cap) and perf86n4 (4 CPU nodes).

## Why perf90n4 failed (2026-12-17)

`FATAL ERROR: data in PRESENT clause was not found on device: pmid`, in
`prescribed_ozone_run` (`!$acc data present(pmid, pint, phis, zi)`).

1. Only the xdsl_ccpp cap establishes device residency: `ccpp_init` does
   `!$acc enter data copyin(phys_state%..., ...)` and the cap syncs host and
   device around CPU code. Nothing else in the model does (the registry-
   generated `physics_types.F90` has no `enter data`). Without the cap's
   directives, no physics data is on the device.
2. Several scheme entry points require device data (strict `present`, or
   `default(present)` with no enclosing data region), so they abort.

Already in our favour: since 2026-11-08 (`resolve-constituent-residency`,
acc-copy-residency) xdsl_ccpp treats an entry-point copy clause as device
data, the same as `present()`. A copy clause is present-or-copy: it uses
data already on the device and copies nothing. So converting the schemes
should leave the xdsl_ccpp caps unchanged.

## The contract for a portable GPU scheme

An entry point gives the same answers whether its array arguments are
host-only or already device-resident:

- One `!$acc data` region in the entry point covering the array arguments
  the kernels use: `copyin` (intent in), `copy` (inout), `copyout` (out),
  `create` (local work arrays). Inner `present` / `default(present)` inside
  that region are fine.
- `update` of an argument only with `if_present`.
- Module data (tables, workspaces) stays the scheme's own business.
- The data region stays in the entry point, never moved into a helper
  routine (xdsl_ccpp reads only the entry point's directives; see the
  2026-12-12 prescribed_ozone regression, where the cap's `update device`
  then clobbered the GPU result).

## Stage 1: xdsl_ccpp without `--directive`

- Module variables with `needs_device_residency` still get
  `!$acc declare create` and `enter data create` without the flag
  (59 lines in perf90n4's `convection_permitting_cap.F90`: `*_vistau`,
  `t_rad`, `pmid_rad`, `pint_rad`, `t_day`, ...). Gate them on
  `--directive`. Required, not cosmetic: a `declare create` variable is
  always present, so a scheme's copy clause would compute on the device
  and never copy back, and CPU code would read stale values.
- Optional: a validation warning listing entry-point arguments that still
  rely on strict presence, to keep new ports portable.
- pytest for both.

## Stage 2: CAM-SIMA host code outside the cap

Audit everything that assumes the cap made the physics state resident:
MPAS d_p/p_d GPU path (`dyn_coupling_impl.F90`, `dycore_state_sync.F90`),
the `physics_types` update helpers, history accumulation, check_energy.
Each must either work with present-or-copy / `if_present` when the state
is not resident or detect that and keep the host path.

### Stage 2 audit (2026-12-18)

Every `!$acc` in CAM-SIMA `src/` outside the physics submodule (MPAS dycore internals
excluded: dycore-owned data, never seen by the schemes):

| Code | Finding | Action |
|---|---|---|
| `cam_comp.F90` -> `dycore_state_sync`: `constituents_enter_device`, `air_composition_enter_device` (whole-run residency, every GPU build) | **Wrong without cap directives**: always present, so schemes' copy clauses compute on the device and never copy back; CPU code reads stale host copies | Done: no-ops under `CAM_CAPS_WITHOUT_DIRECTIVES` |
| MPAS d_p (`dyn_coupling_impl.F90`): `create(cp_or_cv_dycore*)` | **Wrong without cap directives**: values computed on the device are discarded; schemes copy in stale host values | Done: `copyout` under `CAM_CAPS_WITHOUT_DIRECTIVES` (default build unchanged) |
| MPAS d_p WACCM-X path: `update device(cpairv, ...)` without `if_present` | Would abort when not resident | Done: `if_present` |
| MPAS d_p/p_d other clauses (`copy`/`copyin`/`copyout`, `if(on_device)`) | Present-or-copy: correct either way | none |
| `dycore_state_sync` update helpers, `physics_types` generated updates, `orbital_data`, `cam_comp` MUSICA syncs, SE d_p/p_d | All `if_present`: no-ops when not resident | none |
| `physics_types` `zero_device_array` | Guarded by `acc_is_present` | none |
| `hist_buffer.F90` accumulate | Enters a host field itself when not present (`acc_is_present`) | none |
| `tracer_data.F90` device interpolation: `present(pmid, ...)` | Relies on the calling `prescribed_*` scheme's entry data region | stage 3 (scheme side) |
| `aerosol_mmr_host.F90`: `present(constituents, pdeldry)` | Relies on `aerosol_optics_diagnostics`'s entry data region | stage 3 (scheme side) |
| `tracer_data` records, TEMPO/MYNN workspaces etc. | Module-owned device data, managed by their own code | none |

`CAM_CAPS_WITHOUT_DIRECTIVES` is set by `cime_config/cam_config.py` for GPU builds with
`XDSL_CCPP_CAP_DIRECTIVES=FALSE` or `CCPP_GENERATOR=capgen`. Builds with directives
(the normal GPU path) compile exactly the code they did before.

## Stage 3: scheme edits (atmospheric_physics)

Survey of `.meta`-named entry points (2026-12-17; upper bounds -- some are
already inside a copy region or touch only module data, e.g. the `_init`
updates and `mp_tempo_run`): 72 entry points.

| Kind | Entry points |
|---|---|
| `present(...)` | 35 |
| `default(present)` | 26 |
| `update` without `if_present` | 11 |
| `enter`/`exit data` | 8 |

By area: sima_diagnostics 29; MMM compat (MYNN, ntiedtke, GWDO) 12;
RRTMGP wrappers 8; the rest ~23 (zm_convr, prescribed_ozone,
tropopause_find, cloud_condensate_floor, compute_cloud_fraction,
bulk_aerosol_optics, Kessler, PUMAS dimensions, hack_shallow, a few
`_init`s).

Per entry point: add the entry-point data region around the existing
kernels, change strict `present` on arguments to copy clauses, add
`if_present` to argument updates. Arithmetic untouched. Order:
convection_permitting schemes first (needed for the measurement), then
cam4/cam5.

### Stage 3, convection_permitting (2026-12-18, not yet built)

All 111 schemes of `suite_convection_permitting.xml` checked: each entry point's
kernels, and each array passed to a ported library routine (MYNN, ntiedtke, GWDO),
must sit in a copy-clause region or an `enter data` of the scheme. Already portable:
the MMM compat schemes, bulk_aerosol_optics, mp_tempo, the RRTMGP schemes other than
those below, the prescribed_* schemes other than ozone, and the utilities.

| Scheme | Change |
|---|---|
| sima_diagnostics: bl_gwdo, bl_mynn, cldfra_xu_randall, cu_ntiedtke, mp_tempo, sf_mynn, aerosol_optics, rrtmgp (HR) | `data present` -> `data copyin` (inputs only) |
| sima_state, rrtmgp_lw, rrtmgp_sw diagnostics | Outer `data copyin` around the unchanged `data present` (see below) |
| prescribed_ozone | `copyin(pmid, pint, phis, zi)`; `copyin(t, pmiddry) copy(constituents)` |
| tropopause_find | `copyin` inputs, `copyout` outputs, `copy` hstobie_* (written only for TROP_ALG_HYBSTOB) |
| rrtmgp_inputs | New data region around its kernels (had none) |
| rrtmgp_lw/sw_gas_optics_pre | `copyin(rad_const_array, pmid, pint[, idxday])` added to the existing region |
| CAM-SIMA `tracer_data` `interp_time_vert_device` | `pmid` moved from `present` to `copyin` (prescribed_aerosols, volcanic, deposition call `advance_trcdata` with no region of their own) |

Gotcha: a copy clause on an argument that the entry point also uses outside the region
(history output of the whole array or a rank-2 section) makes xdsl_ccpp classify it as
host data (acc-copy-residency "host" rule), which changes the GPU cap (`pdel`,
constituents, `fnl`, `fcnl`, `fcns` lost residency on the first try). Pattern for those:
keep the `present` region and wrap it in `!$acc data copyin(<same list>)`.

Cap gate passed: cap_oracle regeneration before and after the edits, byte-identical
for convection_permitting (perf89n4), cam4, cam5 and Kessler (xdsl249gpu cases).

### Stage 3, cam4/cam5 (2026-12-18, not yet built)

The 70 files with OpenACC used by cam4 or cam5 but not convection_permitting:

| Code | Finding / change |
|---|---|
| 16 sima_diagnostics schemes (ZM x5, convect_shallow x2, diffusion_solver, cloud_cover, cloud_water_paths, cloud_particle_sedimentation, rk_stratiform x2, gravity_wave_drag common/orographic, surface_coupling, tropopause) | Outer `data copyin` around each unchanged `data present` region. Plain conversion to `copyin` changed the cam4/cam5 caps (residency gained and lost), so every one uses the nested pattern |
| micro_pumas_ccpp_dimensions_pre/post | New data region around the `kernels default(present)` copy kernel (inputs `copyin`, outputs `copyout`; every output written in full) |
| `_init` updates in compute_cloud_fraction, gw_common, hack_convect_shallow, cloud_particle_sedimentation, prognostic_cloud_water, zm_convr | Fine: the scheme's own `declare create` module variables |
| PUMAS `micro_pumas_tend`, ZM internals (`buoyan_dilute`, `cldprp`, `closure`, `q1q2_pjr`), `wv_saturation`/`wv_sat_methods` vector routines, `apply_floor`, `cldsav`/`cldovrlap`, `vertical_diffusion_diagnostic_profiles` | Fine: called inside a copy region of their own or of the calling entry point |

Cap gate passed for cam4 and cam5 (xdsl249gpu cases): byte-identical to the caps
generated after the convection_permitting edits.

## Verification (user builds and runs)

1. Cap-diff gate (no run): regenerate cam4, cam5, convection_permitting and
   Kessler caps before and after the scheme edits; byte-identical. Proves
   the xdsl_ccpp GPU path keeps its residency.
2. Host-data replays: a new `build_capture_tests.sh` mode in which the GPU
   driver passes host arrays instead of resident ones; every captured
   scheme bit-for-bit against the CPU replay.
3. Full model: `qpc7_ic_mpascp_gpu` with `XDSL_CCPP_CAP_DIRECTIVES=FALSE`,
   zero tolerance against the CPU baseline; then
   `/cam-sima-perf <id> mpascp_wet gpu vs=perf86n4 ntasks=4 nocapacc env=...`.
4. Normal path unchanged: `/cam-sima-regression <id>gpu nvhpc gpu
   compare=<tag> tests=@mpas`, and a perf run against perf89n4.

## Expected cost

- Without the cap: every scheme copies all its array arguments in and out
  on every call (constituents alone ~120 MB per rank). Likely tens of
  s/day; the GPU node may be slower than the 4 CPU nodes.
- With the xdsl_ccpp cap: unchanged in principle (present-or-copy on
  resident data does the same present-table lookup as `present`, with no
  transfer). Risk: a residency bug that used to abort would now silently
  copy; watch transfer volume in an `acc_time` run after the change.

## Done already

- `XDSL_CCPP_CAP_DIRECTIVES` case variable (CAM-SIMA `cime_config`) and the
  `nocapacc` option of `/cam-sima-perf` (2026-12-17).
