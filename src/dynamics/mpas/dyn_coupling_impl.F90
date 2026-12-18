! Copyright (C) 2025 University Corporation for Atmospheric Research (UCAR)
! SPDX-License-Identifier: Apache-2.0

!> This module, part of the MPAS interface, integrates MPAS dynamical core with CAM-SIMA by
!> implementing the necessary APIs and managing their interaction.
!>
!> It implements the bidirectional coupling between dynamics and physics states.
!> For constituent states, their coupling is handled separately as a special case due to
!> complications in CAM-SIMA.
submodule (dyn_coupling) dyn_coupling_impl
    implicit none
contains
    !> Exchange and/or convert constituent states between CAM-SIMA and MPAS.
    !> If `exchange` is `.true.` and `direction` is "e" or "export", set MPAS state `scalars` from physics state `constituents`.
    !> If `exchange` is `.true.` and `direction` is "i" or "import", set physics state `constituents` from MPAS state `scalars`.
    !> Think of it as "exporting/importing constituent states in CAM-SIMA to/from MPAS".
    !> Otherwise, if `exchange` is `.false.`, no exchange is performed at all.
    !> If `conversion` is `.true.`, appropriate conversion is performed for constituent mixing ratios that have different
    !> definitions between CAM-SIMA and MPAS (i.e., dry/moist).
    !> Otherwise, if `conversion` is `.false.`, no conversion is performed at all.
    !> This subroutine is intentionally designed to have these elaborate controls due to complications in CAM-SIMA.
    !> Some procedures in CAM-SIMA expect constituent states to be dry, while the others expect them to be moist.
    !> (KCW, 2024-09-26)
    !>
    !> GPU builds: once the MPAS state is on the device, the import works on the device copies of `scalars` and
    !> `constituents` (the latter present-or-copied).
    module subroutine dyn_exchange_constituent_states(direction, exchange, conversion)
        ! Module(s) from CAM-SIMA.
        use cam_abortutils, only: check_allocate, endrun
        use cam_constituents, only: const_is_dry, const_is_water_species, &
                                    num_advected
        use cam_logfile, only: debugout_debug, debugout_info
        use dyn_comp, only: advected_constituent_index, dyn_debug_print, kind_dyn_mpas, mpas_dynamical_core
        use dyn_grid, only: ncells_solve
        use physics_types, only: phys_state
        use vert_coord, only: pver
        ! Module(s) from CCPP.
        use cam_ccpp_cap, only: cam_advected_constituents_array
        use ccpp_kinds, only: kind_phys
        ! Module(s) from CESM Share.
        use shr_kind_mod, only: kind_r8 => shr_kind_r8, &
                                len_cx => shr_kind_cx

        character(*), intent(in) :: direction
        logical, intent(in) :: exchange
        logical, intent(in) :: conversion

        character(*), parameter :: subname = 'dyn_coupling::dyn_exchange_constituent_states'
        character(len_cx) :: cerr
        integer :: i, j, k, m
        integer :: ierr
        integer :: n_water
        integer :: ncol, nlev, n_adv                      ! Module values, as local values for device code.
        integer, allocatable :: constituent_index(:)      ! Advected constituent index of each MPAS scalar.
        integer, allocatable :: is_water_species_index(:)
        integer, allocatable :: scalar_index(:)           ! MPAS scalar index of each advected constituent.
        logical :: any_conversion
        logical :: on_device
        logical, allocatable :: is_conversion_needed(:)
        logical, allocatable :: is_scalar_conversion_needed(:) ! `is_conversion_needed` of each MPAS scalar.
        logical, allocatable :: is_water_species(:)
        real(kind_phys), pointer :: constituents(:, :, :) ! This points to CCPP memory.
        real(kind_phys), pointer :: state_pdel(:, :), state_pdeldry(:, :) ! Members of `phys_state`.
        real(kind_r8) :: sigma                            ! Summation of all water species mixing ratios.
        real(kind_r8), allocatable :: sigma_all_q(:, :)   ! Summation of all water species mixing ratios.
        real(kind_dyn_mpas), pointer :: scalars(:, :, :)  ! This points to MPAS memory.

        call dyn_debug_print(debugout_debug, subname // ' entered')

        select case (trim(adjustl(direction)))
            case ('e', 'export')
                if (exchange) then
                    call dyn_debug_print(debugout_info, 'Setting MPAS state "scalars" from physics state "constituents"')
                end if

                if (conversion) then
                    call dyn_debug_print(debugout_info, 'Converting MPAS state "scalars"')
                end if
            case ('i', 'import')
                if (exchange) then
                    call dyn_debug_print(debugout_info, 'Setting physics state "constituents" from MPAS state "scalars"')
                end if

                if (conversion) then
                    call dyn_debug_print(debugout_info, 'Converting physics state "constituents"')
                end if
            case default
                call endrun('Unsupported exchange direction "' // trim(adjustl(direction)) // '"', subname, __LINE__)
        end select

        nullify(constituents)
        nullify(scalars)
        nullify(state_pdel, state_pdeldry)

        allocate(is_conversion_needed(num_advected), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'is_conversion_needed(num_advected)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        allocate(is_water_species(num_advected), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'is_water_species(num_advected)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        do i = 1, num_advected
            ! All constituent mixing ratios in MPAS are dry.
            ! Therefore, conversion in between is needed for any constituent mixing ratios that are not dry in CAM-SIMA.
            is_conversion_needed(i) = .not. const_is_dry(advected_constituent_index(i))
            is_water_species(i) = const_is_water_species(advected_constituent_index(i))
        end do

        any_conversion = any(is_conversion_needed)

        allocate(is_water_species_index(count(is_water_species)), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'is_water_species_index(count(is_water_species))', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        constituents => cam_advected_constituents_array()

        if (.not. associated(constituents)) then
            call endrun('Failed to find variable "constituents"', subname, __LINE__)
        end if

        call mpas_dynamical_core % get_variable_pointer(scalars, 'state', 'scalars', time_level=1)

        on_device = mpas_dynamical_core % state_on_device()

        ncol = ncells_solve
        nlev = pver
        n_adv = num_advected

        if (trim(adjustl(direction)) == 'e' .or. trim(adjustl(direction)) == 'export') then
            allocate(sigma_all_q(pver, ncells_solve), errmsg=cerr, stat=ierr)
            call check_allocate(ierr, subname, &
                'sigma_all_q(pver, ncells_solve)', &
                file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

            allocate(constituent_index(num_advected), is_scalar_conversion_needed(num_advected), &
                errmsg=cerr, stat=ierr)
            call check_allocate(ierr, subname, &
                'constituent_index(num_advected), is_scalar_conversion_needed(num_advected)', &
                file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

            do j = 1, num_advected
                constituent_index(j) = mpas_dynamical_core % map_constituent_index(j)
                is_scalar_conversion_needed(j) = is_conversion_needed(constituent_index(j))
            end do

            ! GPU builds: the constituents are on the host between physics calls (copied in here); the layer
            ! thicknesses are device-resident (resident-physics-state).
            !$acc data if(on_device) create(sigma_all_q) &
            !$acc     copyin(constituents, constituent_index, is_scalar_conversion_needed)

            if (conversion .and. any_conversion) then
                state_pdel => phys_state % pdel
                state_pdeldry => phys_state % pdeldry

                ! The summation term of equation 8 in doi:10.1029/2017MS001257.
                ! Using equation 7 here is not possible because it requires all constituent mixing ratio to be moist
                ! on the RHS of it. There is no such guarantee in CAM-SIMA.
                ! Vertical index order is reversed between CAM-SIMA and MPAS.
                !$acc parallel loop gang vector collapse(2) if(on_device) default(present) &
                !$acc     copyin(state_pdel, state_pdeldry)
                do i = 1, ncol
                    do k = 1, nlev
                        sigma_all_q(k, i) = state_pdel(i, nlev + 1 - k) / state_pdeldry(i, nlev + 1 - k)
                    end do
                end do
            end if

            ! `k` is the vertical index of `scalars`, `pver + 1 - k` that of `constituents`: vertical index order is
            ! reversed between CAM-SIMA and MPAS.
            !$acc parallel loop gang vector collapse(2) if(on_device) default(present)
            do i = 1, ncol
                do k = 1, nlev
                    ! `j` is indexing into `scalars`, so it is regarded as MPAS scalar index.
                    !$acc loop seq
                    do j = 1, n_adv
                        if (exchange) then
                            scalars(j, k, i) = real(constituents(i, nlev + 1 - k, constituent_index(j)), kind_dyn_mpas)
                        end if

                        if (conversion .and. is_scalar_conversion_needed(j)) then
                            ! Equation 8 in doi:10.1029/2017MS001257.
                            scalars(j, k, i) = real(real(scalars(j, k, i), kind_r8) * sigma_all_q(k, i), kind_dyn_mpas)
                        end if
                    end do
                end do
            end do

            !$acc end data

            deallocate(sigma_all_q)
            deallocate(constituent_index, is_scalar_conversion_needed)
        else
            allocate(scalar_index(num_advected), errmsg=cerr, stat=ierr)
            call check_allocate(ierr, subname, &
                'scalar_index(num_advected)', &
                file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

            do j = 1, num_advected
                scalar_index(j) = mpas_dynamical_core % map_mpas_scalar_index(j)
            end do

            is_water_species_index(:) = pack(scalar_index, is_water_species)
            n_water = size(is_water_species_index)

            ! `k` is the vertical index of `constituents`, `pver + 1 - k` that of `scalars`: vertical index order is
            ! reversed between CAM-SIMA and MPAS.
            !$acc parallel loop gang vector collapse(2) if(on_device) default(present) private(sigma) &
            !$acc     copyin(scalar_index, is_water_species_index, is_conversion_needed) copy(constituents)
            do k = 1, nlev
                do i = 1, ncol
                    sigma = 0.0_kind_r8

                    if (conversion .and. any_conversion) then
                        ! The summation term of equation 8 in doi:10.1029/2017MS001257.
                        !$acc loop seq
                        do m = 1, n_water
                            sigma = sigma + real(scalars(is_water_species_index(m), nlev + 1 - k, i), kind_r8)
                        end do

                        sigma = 1.0_kind_r8 + sigma
                    end if

                    ! `j` is indexing into `constituents`, so it is regarded as constituent index.
                    !$acc loop seq
                    do j = 1, n_adv
                        if (exchange) then
                            constituents(i, k, j) = real(scalars(scalar_index(j), nlev + 1 - k, i), kind_r8)
                        end if

                        if (conversion .and. is_conversion_needed(j)) then
                            ! Equation 8 in doi:10.1029/2017MS001257.
                            constituents(i, k, j) = constituents(i, k, j) / sigma
                        end if
                    end do
                end do
            end do

            deallocate(scalar_index)
        end if

        deallocate(is_conversion_needed)
        deallocate(is_water_species)
        deallocate(is_water_species_index)

        nullify(constituents)
        nullify(scalars)
        nullify(state_pdel, state_pdeldry)

        if (trim(adjustl(direction)) == 'e' .or. trim(adjustl(direction)) == 'export') then
            ! Because we are injecting data directly into MPAS memory, halo layers need to be updated manually.
            ! GPU builds: on the device (time level 1, as group "dynamics:scalars_old").
            call mpas_dynamical_core % exchange_halo_group('dynamics:scalars_old', 'state', ['scalars'], time_level=1)
        end if

        call dyn_debug_print(debugout_debug, subname // ' completed')
    end subroutine dyn_exchange_constituent_states

    !> Perform one-way coupling from the dynamics output states to the physics input states.
    !> The other coupling direction is implemented by its counterpart, `physics_to_dynamics_coupling`.
    !> (KCW, 2024-07-31)
    !>
    !> Every loop is over columns `i` and layers, with each point computed exactly as before, so that the same code
    !> runs on the host (CPU builds) and, once the MPAS state is on the device, on the device (GPU builds). There it
    !> reads the device-resident MPAS state and writes the device-resident physics state (resident-physics-state);
    !> physics state variables that no suite put on the device are created for the duration and copied out.
    !> The physics state members are used through pointers: OpenACC kernels do not reference derived-type components.
    module subroutine dynamics_to_physics_coupling()
        ! Module(s) from CAM-SIMA.
        use air_composition, only: dry_air_species_num, thermodynamic_active_species_idx, &
                                   thermodynamic_active_species_num, thermodynamic_active_species_r
        use cam_abortutils, only: check_allocate, endrun
        use cam_constituents, only: const_is_water_species, const_qmin, &
                                    num_advected, num_constituents
        use cam_logfile, only: debugout_debug, debugout_info
        use cam_thermo, only: cam_thermo_dry_air_update
        use dycore_state_sync, only: dycore_state_first_step_update_host
        use dyn_comp, only: advected_constituent_index, dyn_debug_print, kind_dyn_mpas, mpas_dynamical_core
        use dyn_grid, only: ncells_solve
        use dyn_procedures, only: dp_by_hydrostatic_equation, exner_function, omega_of_w_rho, p_by_equation_of_state, &
                                  t_of_tm_qv
        use dynconst, only: constant_g => gravit, constant_rd => rair, constant_rv => rh2o
        use physconst, only: rair
        use physics_types, only: cappav, cp_or_cv_dycore, cp_or_cv_dycore_at_start_of_physics_timestep, &
                                 cpairv, lagrangian_vertical, phys_state, rairv, zvirv
        use runtime_obj, only: cam_runtime_opts
        use string_utils, only: stringify
        use vert_coord, only: pver, pverp
        ! Module(s) from CCPP.
        use cam_ccpp_cap, only: cam_constituents_array, cam_model_const_properties
        use ccpp_constituent_prop_mod, only: ccpp_constituent_prop_ptr_t
        use ccpp_kinds, only: kind_phys
        use geopotential_temp, only: geopotential_temp_run
        use qneg, only: qneg_run
        use static_energy, only: update_dry_static_energy_run
        ! Module(s) from CESM Share.
        use shr_kind_mod, only: kind_r8 => shr_kind_r8, &
                                len_cx => shr_kind_cx

        character(*), parameter :: subname = 'dyn_coupling::dynamics_to_physics_coupling'
        ! Proximity limit, in fraction, on how close `p{,d}_mid` is allowed to be around its surrounding `p{,d}_int`.
        real(kind_r8), parameter :: p_int_mid_proximity_limit = 0.05_kind_r8
        character(len_cx) :: cerr
        integer :: i, k, kk, m, qdx
        integer :: ierr
        integer :: iqv                                  ! MPAS scalar index of water vapor.
        integer :: i_qv                                 ! Constituent index of water vapor.
        integer :: n_water, n_dry, n_active
        integer :: ncol, nlev, nlevp                    ! Module values, as local values for device code.
        integer, pointer :: index_qv
        integer, allocatable :: is_water_species_index(:)
        integer, allocatable :: active_species_idx(:)   ! Constituent index of each thermodynamically active species.
        logical :: on_device
        logical, allocatable :: is_water_species(:)
        real(kind_phys), allocatable :: active_species_r(:)
        real(kind_phys), allocatable :: minimum_constituents(:)
        real(kind_r8) :: const_g, const_rd, const_rv, const_rair
        ! Values of each point. The comments give the meaning; `*_int` are at layer interfaces, `*_mid` at midpoints.
        real(kind_r8) :: sigma_all_q_mid                ! Summation of all water species mixing ratios (kg kg-1).
        real(kind_r8) :: dz                             ! Geometric height difference (m) between layer interfaces.
        real(kind_r8) :: qv_mid                         ! Water vapor mixing ratio (kg kg-1).
        real(kind_r8) :: rhod_mid, rho_mid              ! Dry and full air density (kg m-3).
        real(kind_r8) :: dpd, dp                        ! Dry and full air pressure difference (Pa) between interfaces.
        real(kind_r8) :: tm_mid, t_mid, tv_mid          ! Modified "moist", plain and virtual temperature (K).
        real(kind_r8) :: pd_mid, p_mid                  ! Dry and full non-hydrostatic air pressure (Pa).
        real(kind_phys) :: sum_species                  ! As in `get_R` (`air_composition`).
        real(kind_phys), pointer :: constituents(:, :, :) ! This points to CCPP memory.
        type(ccpp_constituent_prop_ptr_t), pointer :: constituent_properties(:)
        ! MPAS memory.
        real(kind_dyn_mpas), pointer :: exner(:, :)
        real(kind_dyn_mpas), pointer :: rho_zz(:, :)
        real(kind_dyn_mpas), pointer :: scalars(:, :, :)
        real(kind_dyn_mpas), pointer :: theta_m(:, :)
        real(kind_dyn_mpas), pointer :: ucellzonal(:, :), ucellmeridional(:, :), w(:, :)
        real(kind_dyn_mpas), pointer :: zgrid(:, :)
        real(kind_dyn_mpas), pointer :: zz(:, :)
        ! Members of `phys_state`.
        real(kind_phys), pointer :: state_u(:, :), state_v(:, :), state_omega(:, :), state_t(:, :)
        real(kind_phys), pointer :: state_psdry(:), state_ps(:), state_phis(:)
        real(kind_phys), pointer :: state_pintdry(:, :), state_pmiddry(:, :), state_pdeldry(:, :)
        real(kind_phys), pointer :: state_lnpintdry(:, :), state_lnpmiddry(:, :), state_rpdeldry(:, :)
        real(kind_phys), pointer :: state_pint(:, :), state_pmid(:, :), state_pdel(:, :)
        real(kind_phys), pointer :: state_lnpint(:, :), state_lnpmid(:, :), state_rpdel(:, :)
        real(kind_phys), pointer :: state_exner(:, :), state_zi(:, :), state_zm(:, :), state_dse(:, :)

        call dyn_debug_print(debugout_debug, subname // ' entered')

        call dyn_debug_print(debugout_info, 'Preparing for dynamics-physics coupling')

        nullify(index_qv)
        nullify(constituents)
        nullify(constituent_properties)
        nullify(exner, rho_zz, scalars, theta_m, ucellzonal, ucellmeridional, w, zgrid, zz)

        allocate(is_water_species(num_advected), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'is_water_species(num_advected)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        do i = 1, num_advected
            is_water_species(i) = const_is_water_species(advected_constituent_index(i))
        end do

        allocate(is_water_species_index(count(is_water_species)), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'is_water_species_index(count(is_water_species))', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        is_water_species_index(:) = &
            pack([(mpas_dynamical_core % map_mpas_scalar_index(i), i = 1, num_advected)], is_water_species)
        n_water = size(is_water_species_index)

        deallocate(is_water_species)

        allocate(minimum_constituents(num_constituents), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'minimum_constituents(num_constituents)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        do i = 1, num_constituents
            minimum_constituents(i) = const_qmin(i)
        end do

        ! Thermodynamically active species, as `water_composition_update` (`air_composition`) uses them.
        n_dry = dry_air_species_num
        n_active = thermodynamic_active_species_num

        allocate(active_species_idx(n_active), active_species_r(n_active), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'active_species_idx(n_active), active_species_r(n_active)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        do qdx = 1, n_active
            active_species_idx(qdx) = thermodynamic_active_species_idx(qdx)
            active_species_r(qdx) = thermodynamic_active_species_r(qdx)
        end do

        ! Module variables as plain local values for the loops below (device code).
        const_g = constant_g
        const_rd = constant_rd
        const_rv = constant_rv
        const_rair = rair
        ncol = ncells_solve
        nlev = pver
        nlevp = pverp

        call mpas_dynamical_core % get_variable_pointer(index_qv, 'dim', 'index_qv')
        call mpas_dynamical_core % get_variable_pointer(exner, 'diag', 'exner')
        call mpas_dynamical_core % get_variable_pointer(rho_zz, 'state', 'rho_zz', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(scalars, 'state', 'scalars', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(theta_m, 'state', 'theta_m', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(ucellzonal, 'diag', 'uReconstructZonal')
        call mpas_dynamical_core % get_variable_pointer(ucellmeridional, 'diag', 'uReconstructMeridional')
        call mpas_dynamical_core % get_variable_pointer(w, 'state', 'w', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(zgrid, 'mesh', 'zgrid')
        call mpas_dynamical_core % get_variable_pointer(zz, 'mesh', 'zz')

        iqv = index_qv

        constituents => cam_constituents_array()

        if (.not. associated(constituents)) then
            call endrun('Failed to find variable "constituents"', subname, __LINE__)
        end if

        constituent_properties => cam_model_const_properties()

        if (.not. associated(constituent_properties)) then
            call endrun('Failed to find variable "constituent_properties"', subname, __LINE__)
        end if

        state_u => phys_state % u
        state_v => phys_state % v
        state_omega => phys_state % omega
        state_t => phys_state % t
        state_psdry => phys_state % psdry
        state_ps => phys_state % ps
        state_phis => phys_state % phis
        state_pintdry => phys_state % pintdry
        state_pmiddry => phys_state % pmiddry
        state_pdeldry => phys_state % pdeldry
        state_lnpintdry => phys_state % lnpintdry
        state_lnpmiddry => phys_state % lnpmiddry
        state_rpdeldry => phys_state % rpdeldry
        state_pint => phys_state % pint
        state_pmid => phys_state % pmid
        state_pdel => phys_state % pdel
        state_lnpint => phys_state % lnpint
        state_lnpmid => phys_state % lnpmid
        state_rpdel => phys_state % rpdel
        state_exner => phys_state % exner
        state_zi => phys_state % zi
        state_zm => phys_state % zm
        state_dse => phys_state % dse

        ! GPU builds: the MPAS state is on the device from `dyn_init` on.
        on_device = mpas_dynamical_core % state_on_device()

        ! The constituents, the physics state and the composition variables (`cpairv`, `rairv`, `cappav`, `zvirv`,
        ! entered by `cam_init` in every suite) are device-resident: these clauses move only what no suite put on
        ! the device. `cp_or_cv_dycore*` are "create": only schemes read them, and a suite with such a scheme puts
        ! them on the device. With caps that carry no OpenACC (CAM_CAPS_WITHOUT_DIRECTIVES) nothing physics uses
        ! is resident: every clause copies, and `cp_or_cv_dycore*` are "copyout" so the schemes, which copy their
        ! own data in, find current host values.
#ifdef CAM_CAPS_WITHOUT_DIRECTIVES
        !$acc data if(on_device) copy(constituents) &
        !$acc     copyin(is_water_species_index, active_species_idx, active_species_r, minimum_constituents, &
        !$acc            cpairv, rairv, cappav, zvirv) &
        !$acc     copyout(state_u, state_v, state_omega, state_t, state_psdry, state_ps, state_phis, &
        !$acc             state_pintdry, state_pmiddry, state_pdeldry, state_lnpintdry, state_lnpmiddry, state_rpdeldry, &
        !$acc             state_pint, state_pmid, state_pdel, state_lnpint, state_lnpmid, state_rpdel, &
        !$acc             state_exner, state_zi, state_zm, state_dse, &
        !$acc             cp_or_cv_dycore, cp_or_cv_dycore_at_start_of_physics_timestep)
#else
        !$acc data if(on_device) copy(constituents) &
        !$acc     copyin(is_water_species_index, active_species_idx, active_species_r, minimum_constituents, &
        !$acc            cpairv, rairv, cappav, zvirv) &
        !$acc     copyout(state_u, state_v, state_omega, state_t, state_psdry, state_ps, state_phis, &
        !$acc             state_pintdry, state_pmiddry, state_pdeldry, state_lnpintdry, state_lnpmiddry, state_rpdeldry, &
        !$acc             state_pint, state_pmid, state_pdel, state_lnpint, state_lnpmid, state_rpdel, &
        !$acc             state_exner, state_zi, state_zm, state_dse) &
        !$acc     create(cp_or_cv_dycore, cp_or_cv_dycore_at_start_of_physics_timestep)
#endif

        call dyn_exchange_constituent_states(direction='i', exchange=.true., conversion=.false.)

        call dyn_debug_print(debugout_info, 'Setting physics state variables column by column')

        ! Vertical index order is reversed between CAM-SIMA and MPAS: MPAS layer `k` is physics layer `kk`.
        ! Compute thermodynamic and momentum variables at layer midpoints. `p{,d}_mid` are clamped below, once
        ! `p{,d}_int` are known.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present) &
        !$acc     private(kk, sigma_all_q_mid, dz, qv_mid, rhod_mid, rho_mid, dpd, dp, tm_mid, t_mid, tv_mid, &
        !$acc             pd_mid, p_mid)
        do k = 1, nlev
            do i = 1, ncol
                kk = nlev + 1 - k

                ! The summation term of equation 5 in doi:10.1029/2017MS001257.
                sigma_all_q_mid = 0.0_kind_r8
                !$acc loop seq
                do m = 1, n_water
                    sigma_all_q_mid = sigma_all_q_mid + real(scalars(is_water_species_index(m), k, i), kind_r8)
                end do
                sigma_all_q_mid = 1.0_kind_r8 + sigma_all_q_mid

                ! By definition.
                dz = real(zgrid(k + 1, i), kind_r8) - real(zgrid(k, i), kind_r8)
                qv_mid = real(scalars(iqv, k, i), kind_r8)
                rhod_mid = real(rho_zz(k, i) * zz(k, i), kind_r8)

                ! Equation 5 in doi:10.1029/2017MS001257.
                rho_mid = rhod_mid * sigma_all_q_mid

                ! Hydrostatic equation.
                dpd = dp_by_hydrostatic_equation(const_g, rhod_mid, dz)
                dp = dp_by_hydrostatic_equation(const_g, rho_mid, dz)

                ! By definition of Exner function. Also see below.
                tm_mid = real(theta_m(k, i) * exner(k, i), kind_r8)

                ! The paragraph below equation 2.7 in doi:10.5065/1DFH-6P97.
                ! The paragraph below equation 2 in doi:10.1175/MWR-D-11-00215.1.
                t_mid = t_of_tm_qv(const_rd, const_rv, tm_mid, qv_mid)

                ! Equation 16 in doi:10.1029/2017MS001257.
                ! The numerator terms are just `tm_mid` here (i.e., modified "moist" temperature).
                tv_mid = tm_mid / sigma_all_q_mid

                ! Equation of state.
                ! Equation 11 in doi:10.1029/2017MS001257.
                pd_mid = p_by_equation_of_state(const_rd, rhod_mid, t_mid)
                ! Equation 17 in doi:10.1029/2017MS001257.
                p_mid = p_by_equation_of_state(const_rd, rho_mid, tv_mid)

                state_pdeldry(i, kk) = -dpd
                state_pdel(i, kk) = -dp
                state_pmiddry(i, kk) = pd_mid
                state_pmid(i, kk) = p_mid
                state_t(i, kk) = t_mid

                ! Compute momentum variables.

                ! By definition.
                state_u(i, kk) = real(ucellzonal(k, i), kind_r8)
                state_v(i, kk) = real(ucellmeridional(k, i), kind_r8)
                state_omega(i, kk) = &
                    omega_of_w_rho(const_g, 0.5_kind_r8 * real(w(k, i) + w(k + 1, i), kind_r8), rhod_mid)
            end do
        end do

        ! Integrate downward from the model top (physics interface 1). `dp{,d}` of physics layer `kk` is
        ! `-pdel{,dry}(i, kk)`.
        !$acc parallel loop gang vector if(on_device) default(present) private(dpd, dp)
        do i = 1, ncol
            ! By definition.
            state_pintdry(i, 1) = state_pmiddry(i, 1) + 0.5_kind_r8 * (-state_pdeldry(i, 1))
            state_pint(i, 1) = state_pmid(i, 1) + 0.5_kind_r8 * (-state_pdel(i, 1))

            !$acc loop seq
            do kk = 1, nlev
                dpd = -state_pdeldry(i, kk)
                dp = -state_pdel(i, kk)
                state_pintdry(i, kk + 1) = state_pintdry(i, kk) - dpd
                state_pint(i, kk + 1) = state_pint(i, kk) - dp
            end do

            state_psdry(i) = state_pintdry(i, nlevp)
            state_ps(i) = state_pint(i, nlevp)

            state_phis(i) = const_g * real(zgrid(1, i), kind_r8)
        end do

        ! `p{,d}_mid` is not guaranteed to be bounded by `p{,d}_int` because the former is non-hydrostatic
        ! while the latter is hydrostatic. In high-resolution simulations, the former could exceed the latter,
        ! leading to a model crash in physics.
        ! Impose range limits on `p{,d}_mid` so it is bounded by `p{,d}_int` (`clamp`, `dyn_mpas_procedures`).
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present) private(dpd, dp)
        do kk = 1, nlev
            do i = 1, ncol
                dpd = -state_pdeldry(i, kk)
                dp = -state_pdel(i, kk)

                state_pmiddry(i, kk) = max(min(state_pmiddry(i, kk), &
                    state_pintdry(i, kk + 1) + dpd * p_int_mid_proximity_limit), &
                    state_pintdry(i, kk) - dpd * p_int_mid_proximity_limit)
                state_pmid(i, kk) = max(min(state_pmid(i, kk), &
                    state_pint(i, kk + 1) + dp * p_int_mid_proximity_limit), &
                    state_pint(i, kk) - dp * p_int_mid_proximity_limit)

                state_lnpmiddry(i, kk) = log(state_pmiddry(i, kk))
                state_rpdeldry(i, kk) = 1.0_kind_r8 / state_pdeldry(i, kk)

                state_lnpmid(i, kk) = log(state_pmid(i, kk))
                state_rpdel(i, kk) = 1.0_kind_r8 / state_pdel(i, kk)
            end do
        end do

        !$acc parallel loop gang vector collapse(2) if(on_device) default(present)
        do kk = 1, nlevp
            do i = 1, ncol
                state_lnpintdry(i, kk) = log(state_pintdry(i, kk))
                state_lnpint(i, kk) = log(state_pint(i, kk))
            end do
        end do

        call dyn_debug_print(debugout_info, 'Setting physics state variables externally')

        ! Update `cappav`, `cpairv`, `rairv`, `zvirv`, etc. as needed by calling `cam_thermo_dry_air_update`.
        ! Note that this subroutine expects constituents to be dry. It runs on the host (only with
        ! `update_thermodynamic_variables`).
        if (cam_runtime_opts % update_thermodynamic_variables()) then
            !$acc update self(constituents, state_t) if(on_device)
            call cam_thermo_dry_air_update( &
                constituents, phys_state % t, ncells_solve, pver, cam_runtime_opts % update_thermodynamic_variables())
            !$acc update device(cpairv, rairv, cappav, zvirv) if(on_device) if_present
        end if

        ! Update `cp_or_cv_dycore` as `cam_thermo_water_update` does (`water_composition_update`, MPAS branch, with
        ! `get_R`; `air_composition`). Note that this expects constituents to be dry.
        ! Also set `exner`. This variable name is really misleading. It actually represents the reciprocal of Exner
        ! function with respect to surface pressure. This definition is sometimes used for boundary layer work. See
        ! the paragraph below equation 1.5.1c in doi:10.1007/978-94-009-3027-8.
        ! Also note that `cappav` is updated externally by `cam_thermo_dry_air_update`.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present) private(sum_species)
        do k = 1, nlev
            do i = 1, ncol
                if (n_dry == 0) then
                    cp_or_cv_dycore(i, k) = const_rair
                else
                    cp_or_cv_dycore(i, k) = rairv(i, k)
                end if

                sum_species = 1.0_kind_phys ! all dry air species sum to 1
                !$acc loop seq
                do qdx = n_dry + 1, n_active
                    sum_species = sum_species + constituents(i, k, active_species_idx(qdx))
                end do
                !$acc loop seq
                do qdx = n_dry + 1, n_active
                    cp_or_cv_dycore(i, k) = cp_or_cv_dycore(i, k) + &
                        (active_species_r(qdx) * constituents(i, k, active_species_idx(qdx)))
                end do
                cp_or_cv_dycore(i, k) = cp_or_cv_dycore(i, k) / sum_species

                ! internal energy coefficient for MPAS
                ! (equation 92 in Eldred et al. 2023; doi:10.1002/qj.4353)
                cp_or_cv_dycore(i, k) = cp_or_cv_dycore(i, k) * (cpairv(i, k) - rairv(i, k)) / rairv(i, k)

                cp_or_cv_dycore_at_start_of_physics_timestep(i, k) = cp_or_cv_dycore(i, k)

                state_exner(i, k) = 1.0_kind_r8 / exner_function(cappav(i, k), state_ps(i), state_pmid(i, k))
            end do
        end do

        ! Note that constituents become moist after this.
        call dyn_exchange_constituent_states(direction='i', exchange=.false., conversion=.true.)

        ! Impose minimum limits on constituents.
        call qneg_run(subname, ncells_solve, pver, minimum_constituents, constituents, ierr, cerr)

        if (ierr /= 0) then
            call endrun('Failed to impose minimum limits on constituents externally' // new_line('') // &
                'External procedure returned with ' // stringify([ierr]) // ': ' // trim(adjustl(cerr)), &
                subname, __LINE__)
        end if

        ! The `mpas_dynamical_core % map_constituent_index` type-bound function maps MPAS scalar index to
        ! CAM-SIMA *advected* constituent index. Then, the `advected_constituent_index` lookup table maps
        ! *advected* constituent index to *all* constituent index.
        i_qv = advected_constituent_index(mpas_dynamical_core % map_constituent_index(iqv))

        ! Set `zi` (i.e., geopotential height at layer interfaces) and `zm` (i.e., geopotential height at layer midpoints).
        ! Note that `rairv` and `zvirv` are updated externally by `cam_thermo_dry_air_update`.
        call geopotential_temp_run( &
            pver, lagrangian_vertical, pver, 1, pverp, 1, num_constituents, &
            state_lnpint, state_pint, state_pmid, state_pdel, state_rpdel, state_t, &
            constituents(:, :, i_qv), constituents, constituent_properties, &
            rairv, constant_g, zvirv, state_zi, state_zm, ncells_solve, ierr, cerr)

        if (ierr /= 0) then
            call endrun('Failed to set variable "zi" and "zm" externally' // new_line('') // &
                'External procedure returned with ' // stringify([ierr]) // ': ' // trim(adjustl(cerr)), &
                subname, __LINE__)
        end if

        ! Set `dse` (i.e., dry static energy).
        ! Note that `cpairv` is updated externally by `cam_thermo_dry_air_update`.
        call update_dry_static_energy_run( &
            pver, constant_g, state_t, state_zm, state_phis, state_dse, cpairv, ierr, cerr)

        if (ierr /= 0) then
            call endrun('Failed to set variable "dse" externally' // new_line('') // &
                'External procedure returned with ' // stringify([ierr]) // ': ' // trim(adjustl(cerr)), &
                subname, __LINE__)
        end if

        !$acc end data

        ! GPU builds, first step only: host copies of the physics state current for
        ! `phys_timestep_init` (resident-physics-state).
        call dycore_state_first_step_update_host()

        deallocate(is_water_species_index)
        deallocate(minimum_constituents)
        deallocate(active_species_idx, active_species_r)

        nullify(index_qv)
        nullify(constituents)
        nullify(constituent_properties)
        nullify(exner, rho_zz, scalars, theta_m, ucellzonal, ucellmeridional, w, zgrid, zz)
        nullify(state_u, state_v, state_omega, state_t, state_psdry, state_ps, state_phis)
        nullify(state_pintdry, state_pmiddry, state_pdeldry, state_lnpintdry, state_lnpmiddry, state_rpdeldry)
        nullify(state_pint, state_pmid, state_pdel, state_lnpint, state_lnpmid, state_rpdel)
        nullify(state_exner, state_zi, state_zm, state_dse)

        call dyn_debug_print(debugout_debug, subname // ' completed')
    end subroutine dynamics_to_physics_coupling

    !> Perform one-way coupling from the physics output states to the dynamics input states.
    !> The other coupling direction is implemented by its counterpart, `dynamics_to_physics_coupling`.
    !> (KCW, 2024-09-20)
    !>
    !> As in `dynamics_to_physics_coupling`, every loop is over columns `i` and layers `k`, with each point computed
    !> exactly as before, so that the same code runs on the host (CPU builds) and, once the MPAS state is on the device,
    !> on the device (GPU builds). There it reads the device-resident physics tendencies and writes the device-resident
    !> MPAS state and physics tendencies, with the halo exchanges on the device too.
    module subroutine physics_to_dynamics_coupling()
        ! Module(s) from CAM-SIMA.
        use cam_abortutils, only: check_allocate
        use cam_logfile, only: debugout_debug, debugout_info
        use dyn_comp, only: dyn_debug_print, kind_dyn_mpas, mpas_dynamical_core
        use dyn_grid, only: ncells_solve
        use dyn_procedures, only: t_of_theta_rhod_qv, t_of_tm_qv, theta_of_t_rhod_qv, tm_of_t_qv
        use dynconst, only: constant_cpd => cpair, constant_p0 => pref, &
                            constant_rd => rair, constant_rv => rh2o
        use physics_types, only: dtime_phys, phys_tend
        use vert_coord, only: pver
        ! Module(s) from CCPP.
        use ccpp_kinds, only: kind_phys
        ! Module(s) from CESM Share.
        use shr_kind_mod, only: kind_r8 => shr_kind_r8, &
                                len_cx => shr_kind_cx

        character(*), parameter :: subname = 'dyn_coupling::physics_to_dynamics_coupling'
        character(len_cx) :: cerr
        integer :: i, k
        integer :: ierr
        integer :: iqv                                  ! MPAS scalar index of water vapor.
        integer :: ncol, nlev                           ! Module values, as local values for device code.
        integer, pointer :: index_qv
        logical :: on_device
        real(kind_r8) :: const_cpd, const_p0, const_rd, const_rv
        real(kind_phys) :: dt
        ! Values of each point. Variable name suffixes have the following meanings:
        ! `*_prev`: Variable is before being updated by physics.
        ! `*_curr`: Variable is after being updated by physics.
        real(kind_r8) :: qv_curr                        ! Water vapor mixing ratio (kg kg-1).
        real(kind_r8) :: rhod                           ! Dry air density (kg m-3).
        real(kind_r8) :: t_prev, t_curr                 ! Temperature (K).
        real(kind_r8) :: theta_prev, theta_curr         ! Potential temperature (K).
        real(kind_r8) :: thetam_prev, thetam_curr       ! Modified "moist" potential temperature (K).
        real(kind_r8), allocatable :: qv_prev(:, :)     ! Water vapor mixing ratio (kg kg-1)
                                                        ! before being updated by physics.
        ! MPAS memory.
        real(kind_dyn_mpas), pointer :: rho_zz(:, :)
        real(kind_dyn_mpas), pointer :: scalars(:, :, :)
        real(kind_dyn_mpas), pointer :: theta_m(:, :)
        real(kind_dyn_mpas), pointer :: zz(:, :)
        real(kind_dyn_mpas), pointer :: u_tendency(:, :), v_tendency(:, :)
        real(kind_dyn_mpas), pointer :: rho_tendency(:, :)
        real(kind_dyn_mpas), pointer :: theta_m_tendency(:, :)
        ! Members of `phys_tend`.
        real(kind_phys), pointer :: tend_dudt(:, :), tend_dvdt(:, :), tend_dtdt(:, :)

        call dyn_debug_print(debugout_debug, subname // ' entered')

        call dyn_debug_print(debugout_info, 'Preparing for physics-dynamics coupling')

        nullify(index_qv)
        nullify(rho_zz, scalars, theta_m, zz)
        nullify(u_tendency, v_tendency, rho_tendency, theta_m_tendency)
        nullify(tend_dudt, tend_dvdt, tend_dtdt)

        ! Module variables as plain local values for the loops below (device code).
        const_cpd = constant_cpd
        const_p0 = constant_p0
        const_rd = constant_rd
        const_rv = constant_rv
        dt = dtime_phys
        ncol = ncells_solve
        nlev = pver

        call mpas_dynamical_core % get_variable_pointer(index_qv, 'dim', 'index_qv')
        call mpas_dynamical_core % get_variable_pointer(rho_zz, 'state', 'rho_zz', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(scalars, 'state', 'scalars', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(theta_m, 'state', 'theta_m', time_level=1)
        call mpas_dynamical_core % get_variable_pointer(zz, 'mesh', 'zz')
        call mpas_dynamical_core % get_variable_pointer(u_tendency, 'tend_physics', 'tend_uzonal')
        call mpas_dynamical_core % get_variable_pointer(v_tendency, 'tend_physics', 'tend_umerid')
        call mpas_dynamical_core % get_variable_pointer(rho_tendency, 'tend_physics', 'tend_rho_physics')
        call mpas_dynamical_core % get_variable_pointer(theta_m_tendency, 'tend_physics', 'tend_rtheta_physics')

        iqv = index_qv

        tend_dudt => phys_tend % dudt_total
        tend_dvdt => phys_tend % dvdt_total
        tend_dtdt => phys_tend % dtdt_total

        allocate(qv_prev(pver, ncells_solve), errmsg=cerr, stat=ierr)
        call check_allocate(ierr, subname, &
            'qv_prev(pver, ncells_solve)', &
            file='dyn_coupling', line=__LINE__, errmsg=trim(adjustl(cerr)))

        ! GPU builds: the MPAS state is on the device from `dyn_init` on.
        on_device = mpas_dynamical_core % state_on_device()

        ! The physics tendencies are device-resident (resident-physics-state).
        !$acc data if(on_device) create(qv_prev) copyin(tend_dudt, tend_dvdt, tend_dtdt)

        ! Save water vapor mixing ratio before being updated by physics because `tend_rtheta_physics` needs it.
        ! This must be done before calling `dyn_exchange_constituent_states`.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present)
        do i = 1, ncol
            do k = 1, nlev
                qv_prev(k, i) = real(scalars(iqv, k, i), kind_r8)
            end do
        end do

        call dyn_exchange_constituent_states(direction='e', exchange=.true., conversion=.true.)

        ! Set MPAS physics tendency `tend_ru_physics` (i.e., "coupled" tendency of horizontal velocity at edge
        ! interfaces due to physics). In MPAS, a "coupled" variable means that it is multiplied by a vertical metric
        ! term, `rho_zz`. (KCW, 2024-09-11)
        call dyn_debug_print(debugout_info, 'Setting MPAS physics tendency "tend_ru_physics"')

        ! Vertical index order is reversed between CAM-SIMA and MPAS.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present)
        do i = 1, ncol
            do k = 1, nlev
                u_tendency(k, i) = real(tend_dudt(i, nlev + 1 - k) * real(rho_zz(k, i), kind_r8), kind_dyn_mpas)
                v_tendency(k, i) = real(tend_dvdt(i, nlev + 1 - k) * real(rho_zz(k, i), kind_r8), kind_dyn_mpas)
            end do
        end do

        call mpas_dynamical_core % compute_edge_wind(wind_tendency=.true.)

        ! Set MPAS physics tendency `tend_rho_physics` (i.e., "coupled" tendency of dry air density due to physics).
        ! (KCW, 2024-09-11)
        call dyn_debug_print(debugout_info, 'Setting MPAS physics tendency "tend_rho_physics"')

        ! The material derivative of `rho` (i.e., dry air density) is zero for incompressible fluid.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present)
        do i = 1, ncol
            do k = 1, nlev
                rho_tendency(k, i) = 0.0_kind_dyn_mpas
            end do
        end do

        ! Set MPAS physics tendency `tend_rtheta_physics` (i.e., "coupled" tendency of modified "moist" potential
        ! temperature due to physics). (KCW, 2024-09-19)
        call dyn_debug_print(debugout_info, 'Setting MPAS physics tendency "tend_rtheta_physics"')

        ! Vertical index order is reversed between CAM-SIMA and MPAS.
        !$acc parallel loop gang vector collapse(2) if(on_device) default(present) &
        !$acc     private(qv_curr, rhod, t_prev, t_curr, theta_prev, theta_curr, thetam_prev, thetam_curr)
        do i = 1, ncol
            do k = 1, nlev
                qv_curr = real(scalars(iqv, k, i), kind_r8)
                rhod = real(rho_zz(k, i) * zz(k, i), kind_r8)

                thetam_prev = real(theta_m(k, i), kind_r8)
                theta_prev = t_of_tm_qv(const_rd, const_rv, thetam_prev, qv_prev(k, i))
                t_prev = t_of_theta_rhod_qv(const_cpd, const_p0, const_rd, const_rv, theta_prev, rhod, qv_prev(k, i))

                t_curr = t_prev + tend_dtdt(i, nlev + 1 - k) * dt
                theta_curr = theta_of_t_rhod_qv(const_cpd, const_p0, const_rd, const_rv, t_curr, rhod, qv_curr)
                thetam_curr = tm_of_t_qv(const_rd, const_rv, theta_curr, qv_curr)

                theta_m_tendency(k, i) = &
                    real((thetam_curr - thetam_prev) * real(rho_zz(k, i), kind_r8) / dt, kind_dyn_mpas)
            end do
        end do

        !$acc end data

        ! Because we are injecting data directly into MPAS memory, halo layers need to be updated manually.
        ! GPU builds: on the device.
        call mpas_dynamical_core % exchange_halo_group('cam:tend_rho_physics,tend_rtheta_physics', 'tend_physics', &
            [character(len=24) :: 'tend_rho_physics', 'tend_rtheta_physics'])

        deallocate(qv_prev)

        nullify(index_qv)
        nullify(rho_zz, scalars, theta_m, zz)
        nullify(u_tendency, v_tendency, rho_tendency, theta_m_tendency)
        nullify(tend_dudt, tend_dvdt, tend_dtdt)

        call dyn_debug_print(debugout_debug, subname // ' completed')
    end subroutine physics_to_dynamics_coupling
end submodule dyn_coupling_impl
