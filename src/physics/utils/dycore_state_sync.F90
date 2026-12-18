!> Host/device updates of the physics variables that the dynamics-physics coupling
!> writes (resident-physics-state, group C).
!>
!> On GPU builds these variables (registry `memory_space="device"`) live on the device
!> for the whole run. A coupling that writes them on the host (SE; MPAS before its port)
!> updates the device copies before the schemes it calls directly (`qneg`,
!> `geopotential_temp`, `update_dry_static_energy`), and the host copies of what it reads
!> back. The generated `physics_types_phys_state_update_*` routines are not used here:
!> they also carry the device-only energy members of `phys_state`, which the host copies
!> would clobber.
!>
!> "if_present" skips a variable the suite did not put on the device; its host copy is
!> current. Without OpenACC the directives are comments and the routines do nothing.
!>
!> The constituent array (group F) is entered once, at the end of initialization, and
!> stays on the device until finalization. The generated caps still wrap each suite-group
!> call in `enter data copyin` / `exit data copyout`; with the array already present
!> those only change its reference count and move no data, and the caps' own updates
!> around CPU schemes inside the groups keep those schemes correct. Host code that reads
!> the array outside the caps calls `constituents_update_host` first; host code that
!> writes it calls `constituents_update_device` after. This relies on every suite whose
!> schemes use the array on the device bracketing its group calls (the caps do); a suite
!> with no device user of the constituents reads the host copy, which stays current only
!> if nothing writes the device copy (true for the null dycore; an MPAS GPU run of such a
!> suite would need a host update after the dynamics-to-physics coupling).
!>
!> CAM_CAPS_WITHOUT_DIRECTIVES (GPU builds whose caps carry no OpenACC:
!> XDSL_CCPP_CAP_DIRECTIVES=FALSE, or capgen; set by cam_config.py): the enter/exit routines
!> do nothing. Nothing then keeps the constituents or the composition variables on the
!> device; every scheme and the couplings copy them in and out, and the host copies stay
!> current. A resident copy would be wrong there: a scheme's present-or-copy clause would
!> use it and never copy back, and no cap updates the host copy before CPU code reads it.
module dycore_state_sync
   implicit none
   private

   public :: dycore_state_update_device
   public :: dycore_state_update_host
   public :: air_composition_update_device
   public :: air_composition_enter_device
   public :: air_composition_exit_device
   public :: dycore_state_first_step_update_host
   public :: dycore_state_pdel_update_host
   public :: constituents_enter_device
   public :: constituents_exit_device
   public :: constituents_update_device
   public :: constituents_update_host

contains

   !> Device copies of every coupling-written variable from the host copies.
   subroutine dycore_state_update_device()
      use physics_types, only: phys_state, cp_or_cv_dycore, &
                               cp_or_cv_dycore_at_start_of_physics_timestep

      !$acc update device(phys_state%t, phys_state%u, phys_state%v, phys_state%omega, &
      !$acc               phys_state%dse, phys_state%ps, phys_state%psdry, phys_state%phis, &
      !$acc               phys_state%pmid, phys_state%pmiddry, phys_state%pdel, &
      !$acc               phys_state%pdeldry, phys_state%rpdel, phys_state%rpdeldry, &
      !$acc               phys_state%lnpmid, phys_state%lnpmiddry, phys_state%pint, &
      !$acc               phys_state%pintdry, phys_state%lnpint, phys_state%lnpintdry, &
      !$acc               phys_state%zm, phys_state%zi, phys_state%exner, &
      !$acc               cp_or_cv_dycore, cp_or_cv_dycore_at_start_of_physics_timestep) &
      !$acc        if_present
   end subroutine dycore_state_update_device

   !> Host copies of every coupling-written variable from the device copies.
   subroutine dycore_state_update_host()
      use physics_types, only: phys_state, cp_or_cv_dycore, &
                               cp_or_cv_dycore_at_start_of_physics_timestep

      !$acc update self(phys_state%t, phys_state%u, phys_state%v, phys_state%omega, &
      !$acc             phys_state%dse, phys_state%ps, phys_state%psdry, phys_state%phis, &
      !$acc             phys_state%pmid, phys_state%pmiddry, phys_state%pdel, &
      !$acc             phys_state%pdeldry, phys_state%rpdel, phys_state%rpdeldry, &
      !$acc             phys_state%lnpmid, phys_state%lnpmiddry, phys_state%pint, &
      !$acc             phys_state%pintdry, phys_state%lnpint, phys_state%lnpintdry, &
      !$acc             phys_state%zm, phys_state%zi, phys_state%exner, &
      !$acc             cp_or_cv_dycore, cp_or_cv_dycore_at_start_of_physics_timestep) &
      !$acc      if_present
   end subroutine dycore_state_update_host

   !> Device copies of the composition-dependent air properties from the host copies.
   !> No scheme writes them; their only host writer after initialization is
   !> `cam_thermo_dry_air_update` with `update_thermodynamic_variables` (WACCM-X), and the
   !> couplings call this after it.
   subroutine air_composition_update_device()
      use physics_types, only: cpairv, rairv, cappav, zvirv

      !$acc update device(cpairv, rairv, cappav, zvirv) if_present
   end subroutine air_composition_update_device

   !> Put the composition-dependent air properties on the device for the rest of the run
   !> (end of initialization). A suite's `ccpp_init` enters only those its schemes use, but
   !> the MPAS dynamics-to-physics coupling reads them on the device in every suite (e.g.
   !> `cappav` for `exner`); for one already present this only raises the reference count.
   subroutine air_composition_enter_device()
      use physics_types, only: cpairv, rairv, cappav, zvirv

#ifndef CAM_CAPS_WITHOUT_DIRECTIVES
      !$acc enter data copyin(cpairv, rairv, cappav, zvirv)
#endif
   end subroutine air_composition_enter_device

   !> Undo `air_composition_enter_device` (start of finalization, before the physics final
   !> phase, whose caps then copy out what their `ccpp_init` entered).
   subroutine air_composition_exit_device()
      use physics_types, only: cpairv, rairv, cappav, zvirv

#ifndef CAM_CAPS_WITHOUT_DIRECTIVES
      !$acc exit data delete(cpairv, rairv, cappav, zvirv)
#endif
   end subroutine air_composition_exit_device

   !> At the end of the dynamics-to-physics coupling: on the first step of a run (initial
   !> or restart), `phys_timestep_init` copies the host values of all device-resident
   !> physics variables to the device after `physics_read_data`, so the host copies of the
   !> coupling's outputs must be current then.
   subroutine dycore_state_first_step_update_host()
      use time_manager, only: is_first_step, is_first_restart_step

      if (is_first_step() .or. is_first_restart_step()) then
         call dycore_state_update_host()
      end if
   end subroutine dycore_state_first_step_update_host

   !> Host copies of the layer thicknesses that the physics-to-dynamics coupling reads
   !> on the host.
   subroutine dycore_state_pdel_update_host()
      use physics_types, only: phys_state

      !$acc update self(phys_state%pdel, phys_state%pdeldry) if_present
   end subroutine dycore_state_pdel_update_host

   !> Put the constituent array on the device for the rest of the run (end of
   !> initialization: every host writer of initialization has run).
   subroutine constituents_enter_device()
      use ccpp_kinds,   only: kind_phys
      use cam_ccpp_cap, only: cam_constituents_array

      real(kind_phys), pointer :: constituents(:,:,:)

#ifndef CAM_CAPS_WITHOUT_DIRECTIVES
      constituents => cam_constituents_array()
      if (associated(constituents)) then
         !$acc enter data copyin(constituents)
      end if
#endif
   end subroutine constituents_enter_device

   !> Remove the constituent array from the device (start of finalization, before the
   !> physics final phase, whose caps then copy it in and out as during initialization).
   subroutine constituents_exit_device()
      use ccpp_kinds,   only: kind_phys
      use cam_ccpp_cap, only: cam_constituents_array

      real(kind_phys), pointer :: constituents(:,:,:)

#ifndef CAM_CAPS_WITHOUT_DIRECTIVES
      constituents => cam_constituents_array()
      if (associated(constituents)) then
         ! (no if_present: nvfortran rejects it on exit data; a delete of data that is
         ! not present does nothing)
         !$acc exit data delete(constituents)
      end if
#endif
   end subroutine constituents_exit_device

   !> Device copy of the constituent array from the host copy (after a host writer).
   subroutine constituents_update_device()
      use ccpp_kinds,   only: kind_phys
      use cam_ccpp_cap, only: cam_constituents_array

      real(kind_phys), pointer :: constituents(:,:,:)

      constituents => cam_constituents_array()
      if (associated(constituents)) then
         !$acc update device(constituents) if_present
      end if
   end subroutine constituents_update_device

   !> Host copy of the constituent array from the device copy (before a host reader).
   subroutine constituents_update_host()
      use ccpp_kinds,   only: kind_phys
      use cam_ccpp_cap, only: cam_constituents_array

      real(kind_phys), pointer :: constituents(:,:,:)

      constituents => cam_constituents_array()
      if (associated(constituents)) then
         !$acc update self(constituents) if_present
      end if
   end subroutine constituents_update_host

end module dycore_state_sync
