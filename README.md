# omega-intel

Pure seeded-Omega (`om2`) Intel Xe2/Xe3 (Lunar Lake, Battlemage / Arc, Panther Lake) GPU engine: direct Linux `drm/xe` userspace compute driver, Xe3 CCS batch buffer builder, 128-bit Intel Xe EU ISA encoder, and OpenCL/Vulkan SPIR-V connector.

Built directly by the pinned seeded compiler `seed/out/omc` from [`omega-mv`](https://github.com/drakestapleton/omega-mv) (`OMEGA_CORE.lock`), with zero C, zero `libdrm`, zero Intel NEO / `compute-runtime`, zero `libOpenCL`, and zero `libze_loader` on the forward execution path.

## Repository Layout

| Path | Role |
| --- | --- |
| `OMEGA_CORE.lock` | Pinned `omega-mv` commit (`5132074dcc8a4a55e7acaa06be9d9b8698ead402`) and seeded `omc` SHA-256 (`85b84c6de85083e4d9d2368015c1ddcab3d863aada922be0e63d774dddf23134`). |
| `om/xe/requests.tsv` | Linux `drm/xe` UAPI ioctl numbers, struct sizes, and little-endian field offsets (11 ioctls + 2 auxiliary structs, verified against `/usr/include/drm/xe_drm.h`). |
| `om/xe/records.om` | Pure-Omega little-endian wire-record serializer for `om/xe/requests.tsv` (zero-initialized reserved/pad fields, strict bounds). |
| `om/xe/batch.om` | Intel Xe3 (`Xe3Core` / Panther Lake) CCS batch buffer builder and validator (`PIPELINE_SELECT`, `STATE_BASE_ADDRESS`, `STATE_COMPUTE_MODE`, `CFE_STATE`, `COMPUTE_WALKER`, `PIPE_CONTROL`, `MI_BATCH_BUFFER_END`, and standalone `fence` batches). |
| `om/xe/isa.om` | Intel Xe2/Xe3 EU 128-bit instruction encoder and validator (`vadd`, `fsum16`, `gemm16`, `rmsnorm`, explicit SWSB dependency tokens, LSC stateless A64 D32 `send` descriptors, IEEE-754 `math.invm` + `madm` reciprocal refinement, mandatory EOT termination). |
| `om/xe/plan.om` | Deterministic 12-step `drm/xe` compute submission plan emitter (`vadd`, `fsum16`, `gemm16`, `rmsnorm`). |
| `om/xe/launch.om` | Pure-Omega `drm/xe` userspace compute driver (`selftest`, `probe`, `fence-test`): queries `DRM_IOCTL_XE_DEVICE_QUERY` (`ENGINES` + `MEM_REGIONS`), creates VM and WB BOs, maps via `XE_GEM_MMAP_OFFSET` + `kfdmap`, binds with Panther Lake coherent SYSMEM `pat_index=1`, submits CCS `PIPE_CONTROL` QWORD fence batch via `XE_EXEC`, and polls completion. Compiles to static ELF for both AArch64 and `target x86linux`. |
| `om/intel_connector.om` | Intel Xe2/Xe3 `TargetDesc` hardware profile table (`xe2-lnl`, `xe2-bmg`, `xe3-ptl`), fail-closed physical contract checker (SLM, GRF budget, SIMD16/32 subgroup width, workgroup bounds, ISA features), workload router (`drm/xe` CCS vs. OpenCL SPIR-V `cl_khr_il_program` vs. Vulkan `GLCompute` SPIR-V `omega-spirv`), and honest `/dev/dri/renderD*` silicon probe. Compiles to static ELF for both AArch64 and `target x86linux`. |
| `tables/intel-opencl.tsv` | Reference bit-exact SHA-256 verification table for Intel OpenCL (`cl`) and Vulkan (`vk`) SPIR-V kernels (`vadd`, `fsum16`, `gemm16`). |
| `tables/intel-rmsnorm.tsv` | Reference bit-exact SHA-256 verification table for Intel OpenCL (`cl`) and Vulkan (`vk`) SPIR-V `rmsnorm`. |
| `gate.sh` | Fail-closed verification gate auto-detecting `x86_64` vs. `aarch64`. |

## Intel Xe2/Xe3 Connector & Routing Architecture

`om/intel_connector.om` models three Intel Xe hardware profiles under Omega's `TargetDesc` contract model:

| Target ID | Silicon | Xe-Cores / XVEs | Subgroup Width | GRF Budget (Std / Large) | SLM Max | L2 Cache | Memory Domain (`pat_index`) | Features |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `xe2-lnl` | Intel Xe2-LPG (Lunar Lake) | 8 / 64 | SIMD16, SIMD32 | 128 / 256 | 128 KiB (`131072 B`) | 8 MiB | Coherent SYSMEM (`pat_index=1`) | XMX, DPAS, BF16, INT8, LSC A64, `drm/xe`, OpenCL SPIR-V, Vulkan SPIR-V |
| `xe2-bmg` | Intel Xe2-HPG (Battlemage / Arc) | 20 / 160 | SIMD16, SIMD32 | 128 / 256 | 128 KiB (`131072 B`) | 18 MiB | Discrete VRAM (`pat_index=0`) | XMX, DPAS, BF16, INT8, LSC A64, `drm/xe`, OpenCL SPIR-V, Vulkan SPIR-V |
| `xe3-ptl` | Intel Xe3-LPG (Panther Lake) | 12 / 96 | SIMD16, SIMD32 | 128 / 256 | 128 KiB (`131072 B`) | 16 MiB | Coherent SYSMEM (`pat_index=1`) | XMX, DPAS, BF16, INT8, LSC A64, `drm/xe`, OpenCL SPIR-V, Vulkan SPIR-V, FP8 |

### Workload Routing Policy (`auto` mode)

1. **Pre-route Physical Contract Check (Fail-Closed)**:
   - `code=1` (`unknown_target`): unrecognized target profile.
   - `code=2` (`slm_overflow`): requested SLM exceeds `131072` bytes (128 KiB).
   - `code=3` (`grf_budget_exceeded`): requested GRFs `== 0` or `> 256`, or `> 128` when forcing `drm-xe` (since `om/xe/batch.om` configures `STATE_COMPUTE_MODE` with `LargeGrfMode=0`).
   - `code=4` (`invalid_subgroup_simd_width`): subgroup width not in `{16, 32}`.
   - `code=5` (`invalid_workgroup_size`): workgroup size `== 0`, `> 1024`, or not a multiple of the subgroup SIMD width.
   - `code=6` (`missing_hardware_feature`): requested feature mask not supported on the target (e.g., FP8 on Xe2-LNL).
   - `code=7` (`kernel_incompatible_with_backend`): non-native kernel forced onto `drm-xe`.
2. **Backend Selection**:
   - **Native `drm/xe` CCS (`om/xe/launch.om`)**: native Xe kernels (`vadd`, `fsum16`, `gemm16`, `rmsnorm`, `fence`) within the standard 128-GRF budget.
   - **OpenCL SPIR-V (`cl_khr_il_program`)**: generic `ocl-compute` workloads, explicit `opencl` mode, or native kernels requiring Large GRF mode (`129..256` GRFs).
   - **Vulkan `GLCompute` SPIR-V (`omega-spirv`)**: `vk-compute` workloads or explicit `vulkan` mode.

## Running the Gate

Requires a sibling `../omega-mv` checkout (or `OMC=/path/to/omc` matching `OMEGA_CORE.lock`). On `x86_64` hosts, `qemu-aarch64-static` executes the AArch64 `omc` compiler while `target x86linux` binaries execute natively on the Linux x86-64 kernel.

```sh
sh gate.sh
```

## Qualification & Verdict Table

Following Omega's evidence discipline, host and emulated checks are never reported as hardware qualification:

| Check | Environment | Verdict | Notes |
| --- | --- | --- | --- |
| Pinned `omc` SHA-256 & 2x deterministic AArch64 + `x86linux` compilation | Linux `x86_64` (`qemu-aarch64-static` + `omc`) | `HOST_VERIFIED` (`PASS`) | Byte-for-byte identical across 2x builds for all 6 `.om` units (`records`, `batch`, `isa`, `plan`, `launch`, `intel_connector`) |
| `launch` 11-ioctl `DRM_IOCTL_XE_*` `-EBADF` selftest (AArch64) | Linux `x86_64` via `qemu-aarch64-static` | `HOST_VERIFIED` (`PASS`) | `XE_SELFTEST PASS ebadf=-9` |
| `launch-x86` 11-ioctl `DRM_IOCTL_XE_*` `-EBADF` selftest (native `x86linux`) | **Native Linux `x86_64` kernel** | `HOST_VERIFIED` (`PASS`) | Static x86-64 ELF (`target x86linux`) verified natively against Linux kernel (`XE_SELFTEST PASS ebadf=-9`) |
| `drm/xe` wire-record sizes (13 records), Xe3 CCS batch, Xe3 EU ISA, 12-step plan + negative controls | Linux `x86_64` via `qemu-aarch64-static` | `HOST_VERIFIED` (`PASS`) | Rejects bad `XE_VM_CREATE` size at compile time, invalid CCS packets, and missing-EOT ISA |
| `intel_connector` routing + physical contract refusals (AArch64 + native `x86linux`) | Emulated AArch64 + **Native Linux `x86_64`** | `HOST_VERIFIED` (`PASS`) | 6 positive routes + 7 internal + 6 CLI fail-closed refusals; honest `BLOCKED_HARDWARE` / `NOT_RUN` probe |
| Physical Intel Panther Lake (Xe3) / Lunar Lake / Arc Battlemage (Xe2) `/dev/dri/renderD*` silicon execution | Physical Intel Xe GPU | `NOT_RUN` (`BLOCKED_HARDWARE`) | No physical Intel Xe GPU attached to build/verification host |

## License

Licensed under the Apache License, Version 2.0 (see [`LICENSE`](LICENSE)).
