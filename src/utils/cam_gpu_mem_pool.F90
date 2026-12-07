module cam_gpu_mem_pool
   !! Optional release threshold for the device's CUDA stream-ordered memory
   !! pool. With NVCOMPILER_ACC_CUDA_MEMALLOCASYNC=1 the nvhpc OpenACC runtime
   !! allocates device memory with cuMemAllocAsync from the device's current
   !! pool, whose release threshold is 0 by default: every stream or context
   !! synchronize returns the pool's unused memory to the driver, and the next
   !! large allocation maps memory again. A threshold of N MiB lets the pool keep
   !! up to N MiB of freed memory per rank for reuse (a bounded cache).
   !!
   !! Set by the environment variable CAM_GPU_POOL_RELEASE_THRESHOLD_MB (MiB).
   !! Unset, empty or negative: nothing is changed. CPU builds (compiled
   !! without OpenACC, ccs_config Depends.nvhpc HOST_GPU_OBJS) do nothing.
   !! Answers do not depend on it.

   implicit none
   private

   public :: cam_gpu_mem_pool_init

   character(len=*), parameter :: env_name = 'CAM_GPU_POOL_RELEASE_THRESHOLD_MB'

contains

   subroutine cam_gpu_mem_pool_init()
#ifdef _OPENACC
      use iso_c_binding, only: c_int, c_int64_t, c_ptr
      use openacc,       only: acc_init, acc_get_device_num, acc_device_nvidia
      use spmd_utils,    only: masterproc
      use cam_logfile,   only: iulog

      interface
         function cudaSetDevice(device) bind(c, name='cudaSetDevice') result(ierr)
            import :: c_int
            integer(c_int), value :: device
            integer(c_int)        :: ierr
         end function cudaSetDevice
         function cudaDeviceGetMemPool(pool, device) bind(c, name='cudaDeviceGetMemPool') &
              result(ierr)
            import :: c_int, c_ptr
            type(c_ptr)           :: pool    ! cudaMemPool_t *
            integer(c_int), value :: device
            integer(c_int)        :: ierr
         end function cudaDeviceGetMemPool
         function cudaMemPoolSetAttribute(pool, attr, val) &
              bind(c, name='cudaMemPoolSetAttribute') result(ierr)
            import :: c_int, c_int64_t, c_ptr
            type(c_ptr), value    :: pool
            integer(c_int), value :: attr
            integer(c_int64_t)    :: val     ! void * to a cuuint64_t
            integer(c_int)        :: ierr
         end function cudaMemPoolSetAttribute
         function cudaMemPoolGetAttribute(pool, attr, val) &
              bind(c, name='cudaMemPoolGetAttribute') result(ierr)
            import :: c_int, c_int64_t, c_ptr
            type(c_ptr), value    :: pool
            integer(c_int), value :: attr
            integer(c_int64_t)    :: val
            integer(c_int)        :: ierr
         end function cudaMemPoolGetAttribute
      end interface

      ! enum cudaMemPoolAttr (driver_types.h)
      integer(c_int), parameter :: cudaMemPoolAttrReleaseThreshold = 4_c_int

      character(len=32)  :: env_val
      integer            :: env_len, env_stat, ios
      integer            :: threshold_mb
      integer(c_int)     :: device, ierr
      integer(c_int64_t) :: threshold, threshold_set
      type(c_ptr)        :: pool
      integer(8)         :: clock_rate, t0, t1, t2, t3  ! wall clock (system_clock)

      call get_environment_variable(env_name, env_val, env_len, env_stat)
      if (env_stat /= 0 .or. env_len == 0) return
      read(env_val, *, iostat=ios) threshold_mb
      if (ios /= 0) then
         if (masterproc) write(iulog, '(4a)') 'cam_gpu_mem_pool_init: ignoring ', env_name, &
              ' = ', trim(env_val)
         return
      end if
      if (threshold_mb < 0) return

      ! the device the OpenACC runtime uses (one per rank under mpibind)
      call system_clock(t0, clock_rate)
      call acc_init(acc_device_nvidia)
      device = int(acc_get_device_num(acc_device_nvidia), c_int)
      call system_clock(t1)
      ierr = cudaSetDevice(device)
      if (ierr == 0) ierr = cudaDeviceGetMemPool(pool, device)
      call system_clock(t2)
      threshold = int(threshold_mb, c_int64_t) * 1048576_c_int64_t
      if (ierr == 0) ierr = cudaMemPoolSetAttribute(pool, cudaMemPoolAttrReleaseThreshold, threshold)
      call system_clock(t3)
      threshold_set = -1_c_int64_t
      if (ierr == 0) ierr = cudaMemPoolGetAttribute(pool, cudaMemPoolAttrReleaseThreshold, &
           threshold_set)
      if (masterproc) then
         if (ierr == 0) then
            write(iulog, '(a,i0,a,i0,a)') 'cam_gpu_mem_pool_init: device ', device, &
                 ' memory pool release threshold ', threshold_set / 1048576_c_int64_t, ' MiB'
            write(iulog, '(a,3(f0.3,a))') 'cam_gpu_mem_pool_init: seconds: acc_init ', &
                 real(t1 - t0) / real(clock_rate), ', get pool ', real(t2 - t1) / real(clock_rate), &
                 ', set threshold ', real(t3 - t2) / real(clock_rate), ' (rank 0)'
         else
            write(iulog, '(a,i0,a)') 'cam_gpu_mem_pool_init: CUDA error ', ierr, &
                 '; release threshold unchanged'
         end if
      end if
#endif
   end subroutine cam_gpu_mem_pool_init

end module cam_gpu_mem_pool
