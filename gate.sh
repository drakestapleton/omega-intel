#!/bin/sh
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
# gate.sh -- Fail-closed verification gate for drakestapleton/omega-intel.
# Verifies pinned omc SHA-256, 2x deterministic AArch64 + x86linux compilation,
# native Linux x86-64 11-ioctl drm/xe selftest, CCS batch / Xe3 ISA / plan checks,
# Intel Xe2/Xe3 TargetDesc connector routing + contract refusals, and negative controls.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
cd "$ROOT"

# 1. Load pinned OMEGA_CORE.lock
if [ ! -f "$ROOT/OMEGA_CORE.lock" ]; then
    echo "FAIL: missing OMEGA_CORE.lock" >&2
    exit 1
fi
# shellcheck disable=SC1091
. "$ROOT/OMEGA_CORE.lock"

OMC="${OMC:-$ROOT/../omega-mv/seed/out/omc}"
if [ ! -x "$OMC" ]; then
    echo "FAIL: seeded compiler not found or not executable at OMC=$OMC" >&2
    exit 3
fi

ACTUAL_SHA=$(sha256sum "$OMC" | awk '{print $1}')
if [ "$ACTUAL_SHA" != "$OMEGA_OMC_SHA256" ]; then
    echo "FAIL: omc SHA-256 mismatch: got $ACTUAL_SHA expected $OMEGA_OMC_SHA256" >&2
    exit 1
fi
echo "PASS omc_pin sha256=$ACTUAL_SHA"

# 2. Auto-detect host architecture (x86_64 vs aarch64)
ARCH=$(uname -m)
RUN_A64=""
RUN_X86=""
CAN_RUN_X86=0
case "$ARCH" in
    x86_64|amd64)
        if ! command -v qemu-aarch64-static >/dev/null 2>&1; then
            echo "FAIL: x86_64 host requires qemu-aarch64-static to execute AArch64 omc" >&2
            exit 1
        fi
        RUN_A64="qemu-aarch64-static"
        RUN_X86=""
        CAN_RUN_X86=1
        ;;
    aarch64|arm64)
        RUN_A64=""
        if command -v qemu-x86_64-static >/dev/null 2>&1; then
            RUN_X86="qemu-x86_64-static"
            CAN_RUN_X86=1
        fi
        ;;
    *)
        echo "FAIL: unsupported host architecture: $ARCH" >&2
        exit 1
        ;;
esac
echo "INFO host_arch=$ARCH a64_runner=${RUN_A64:-native} x86_runner=${RUN_X86:-native} can_run_x86=$CAN_RUN_X86"

TMP="$ROOT/build/gate.$$"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

# Deterministic 2x compilation helper for AArch64
compile_a64_2x() {
    src="$1"
    out="$2"
    $RUN_A64 "$OMC" < "$src" > "${out}.1"
    $RUN_A64 "$OMC" < "$src" > "${out}.2"
    cmp -s "${out}.1" "${out}.2" || { echo "FAIL: nondeterministic AArch64 build for $src" >&2; exit 1; }
    mv -f "${out}.1" "$out"
    rm -f "${out}.2"
    chmod 755 "$out"
    sha=$(sha256sum "$out" | awk '{print $1}')
    echo "PASS build_a64_2x $src sha256=$sha"
}

# Deterministic 2x compilation helper for target x86linux
compile_x86_2x() {
    src="$1"
    out="$2"
    (printf 'target x86linux\n'; cat "$src") | $RUN_A64 "$OMC" > "${out}.1"
    (printf 'target x86linux\n'; cat "$src") | $RUN_A64 "$OMC" > "${out}.2"
    cmp -s "${out}.1" "${out}.2" || { echo "FAIL: nondeterministic x86linux build for $src" >&2; exit 1; }
    mv -f "${out}.1" "$out"
    rm -f "${out}.2"
    chmod 755 "$out"
    sha=$(sha256sum "$out" | awk '{print $1}')
    echo "PASS build_x86_2x $src sha256=$sha"
}

# 3. 2x deterministic compilation of all pure-Omega units
compile_a64_2x om/xe/records.om "$TMP/records"
compile_a64_2x om/xe/batch.om "$TMP/batch"
compile_a64_2x om/xe/isa.om "$TMP/isa"
compile_a64_2x om/xe/plan.om "$TMP/plan"
compile_a64_2x om/xe/launch.om "$TMP/launch"
compile_x86_2x om/xe/launch.om "$TMP/launch-x86"
compile_a64_2x om/intel_connector.om "$TMP/intel_connector"
compile_x86_2x om/intel_connector.om "$TMP/intel_connector-x86"

# 4. Run launch selftest on AArch64 (all 11 drm/xe ioctls return -EBADF)
OUT_L_A64=$($RUN_A64 "$TMP/launch" selftest)
printf '%s\n' "$OUT_L_A64" | grep -q "XE_SELFTEST PASS ebadf=-9" || {
    echo "FAIL: AArch64 launch selftest output mismatch: $OUT_L_A64" >&2
    exit 1
}
echo "PASS launch_selftest_a64 ($OUT_L_A64)"

# 5. Run launch-x86 selftest NATIVELY on Linux x86-64 (real kernel -EBADF check on all 11 DRM_IOCTL_XE_*)
if [ "$CAN_RUN_X86" -eq 1 ]; then
    OUT_L_X86=$($RUN_X86 "$TMP/launch-x86" selftest)
    printf '%s\n' "$OUT_L_X86" | grep -q "XE_SELFTEST PASS ebadf=-9" || {
        echo "FAIL: x86linux launch selftest output mismatch: $OUT_L_X86" >&2
        exit 1
    }
    echo "PASS launch_selftest_x86linux_${RUN_X86:-native} ($OUT_L_X86)"
else
    echo "INFO launch_selftest_x86linux NOT_RUN (no x86_64 runner on $ARCH)"
fi

# 6. Compiler negative control: wrong XE_VM_CREATE struct size (16 != 32) refused by omc
cat > "$TMP/bad_sz.om" <<'EOF'
om2
fn main to int
r = new uchar 32 0
ret int kfdctl -1 3223348291 r 0 16
end
EOF
if $RUN_A64 "$OMC" < "$TMP/bad_sz.om" > "$TMP/bad_sz" 2>/dev/null; then
    echo "FAIL: omc accepted malformed XE_VM_CREATE size=16" >&2
    exit 1
fi
echo "PASS negctrl_omc_bad_ioctl_size"

# 7. Verify all 13 drm/xe wire-record sizes in om/xe/requests.tsv
check_rec_sz() {
    idx="$1"
    want="$2"
    $RUN_A64 "$TMP/records" om/xe/requests.tsv "$idx" > "$TMP/rec.bin"
    got=$(wc -c < "$TMP/rec.bin" | tr -d ' ')
    if [ "$got" != "$want" ]; then
        echo "FAIL: requests.tsv record $idx size=$got expected=$want" >&2
        exit 1
    fi
}
check_rec_sz 0 40
check_rec_sz 1 56
check_rec_sz 2 40
check_rec_sz 3 32
check_rec_sz 4 24
check_rec_sz 5 136
check_rec_sz 6 48
check_rec_sz 7 24
check_rec_sz 8 56
check_rec_sz 9 72
check_rec_sz 10 8
check_rec_sz 11 48
check_rec_sz 12 8
echo "PASS drm_xe_wire_records count=13"

# 8. Verify CCS batch, Xe3 EU ISA, and 12-step plan for all 4 kernels + fence batch
for k in vadd fsum16 gemm16 rmsnorm; do
    $RUN_A64 "$TMP/batch" emit 4294967296 4299161600 4303355904 1 16384 1 1 16 > "$TMP/b16.bin"
    $RUN_A64 "$TMP/batch" check "$TMP/b16.bin"
    $RUN_A64 "$TMP/batch" emit 4294967296 4299161600 4303355904 1 16384 1 1 32 > "$TMP/b32.bin"
    $RUN_A64 "$TMP/batch" check "$TMP/b32.bin"
    $RUN_A64 "$TMP/isa" emit "$k" > "$TMP/k.bin"
    $RUN_A64 "$TMP/isa" check "$TMP/k.bin"
    $RUN_A64 "$TMP/plan" "$k" > "$TMP/plan.txt"
    grep -q "XE_PLAN kernel=$k steps=12" "$TMP/plan.txt" || {
        echo "FAIL: unexpected plan output for $k" >&2
        exit 1
    }
done
$RUN_A64 "$TMP/batch" fence 4303355904 305419896 > "$TMP/fence.bin"
$RUN_A64 "$TMP/batch" check "$TMP/fence.bin"
echo "PASS xe3_ccs_batch_isa_plan kernels=4+fence"

# 9. Negative control: invalid CCS batch packet rejected
printf 'BAD_BATCH_000000000000000000000000000000000000000000000000000000' > "$TMP/bad_batch.bin"
if $RUN_A64 "$TMP/batch" check "$TMP/bad_batch.bin" >/dev/null 2>&1; then
    echo "FAIL: batch checker accepted invalid CCS packet" >&2
    exit 1
fi
echo "PASS negctrl_invalid_ccs_batch"

# 10. Negative control: missing EOT in gemm16 ISA (truncated to 64 bytes) rejected
$RUN_A64 "$TMP/isa" emit gemm16 > "$TMP/gemm.bin"
dd if="$TMP/gemm.bin" of="$TMP/noeot.bin" bs=1 count=64 2>/dev/null
if $RUN_A64 "$TMP/isa" check "$TMP/noeot.bin" >/dev/null 2>&1; then
    echo "FAIL: isa checker accepted gemm16 binary missing EOT" >&2
    exit 1
fi
echo "PASS negctrl_missing_eot_isa"

# 11. Verify SPIR-V OpenCL/Vulkan reference tables
for id in vadd-cl fsum16-cl gemm16-cl vadd-vk fsum16-vk gemm16-vk; do
    grep -q "^${id}	" tables/intel-opencl.tsv || { echo "FAIL: missing $id in tables/intel-opencl.tsv" >&2; exit 1; }
done
for id in rmsnorm-cl rmsnorm-vk; do
    grep -q "^${id}	" tables/intel-rmsnorm.tsv || { echo "FAIL: missing $id in tables/intel-rmsnorm.tsv" >&2; exit 1; }
done
echo "PASS spirv_tables intel-opencl.tsv(6)+intel-rmsnorm.tsv(2)"

# 12. Verify intel_connector.om on BOTH AArch64 and x86linux (positive routing + negative contract refusals)
$RUN_A64 "$TMP/intel_connector" profiles > "$TMP/prof.a64"
OUT_IC_A64=$($RUN_A64 "$TMP/intel_connector" selftest)
printf '%s\n' "$OUT_IC_A64" | grep -q "INTEL_CONNECTOR_SELFTEST PASS checks=6 controls=7" || {
    echo "FAIL: AArch64 intel_connector selftest failed: $OUT_IC_A64" >&2
    exit 1
}
echo "PASS intel_connector_a64 ($OUT_IC_A64)"

if [ "$CAN_RUN_X86" -eq 1 ]; then
    $RUN_X86 "$TMP/intel_connector-x86" profiles > "$TMP/prof.x86"
    cmp -s "$TMP/prof.a64" "$TMP/prof.x86" || { echo "FAIL: profiles output diverged between a64 and x86linux" >&2; exit 1; }

    OUT_IC_X86=$($RUN_X86 "$TMP/intel_connector-x86" selftest)
    printf '%s\n' "$OUT_IC_X86" | grep -q "INTEL_CONNECTOR_SELFTEST PASS checks=6 controls=7" || {
        echo "FAIL: x86linux intel_connector selftest failed: $OUT_IC_X86" >&2
        exit 1
    }
    echo "PASS intel_connector_x86linux_${RUN_X86:-native} ($OUT_IC_X86)"

    # Explicit positive CLI routing checks (drm/xe CCS, OpenCL SPIR-V, Vulkan GLCompute SPIR-V)
    R_XE=$($RUN_X86 "$TMP/intel_connector-x86" route xe3-ptl auto rmsnorm 65536 96 16 64 256)
    printf '%s\n' "$R_XE" | grep -q "backend=drm-xe-ccs(om/xe/launch.om)" || { echo "FAIL: expected drm-xe route, got: $R_XE" >&2; exit 1; }

    R_OCL=$($RUN_X86 "$TMP/intel_connector-x86" route xe2-lnl auto gemm16 65536 192 16 128 2)
    printf '%s\n' "$R_OCL" | grep -q "backend=opencl-spirv(cl_khr_il_program)" || { echo "FAIL: expected opencl route, got: $R_OCL" >&2; exit 1; }

    R_VK=$($RUN_X86 "$TMP/intel_connector-x86" route xe2-bmg auto vk-compute 32768 128 32 256 128)
    printf '%s\n' "$R_VK" | grep -q "backend=vulkan-spirv(omega-spirv-glcompute)" || { echo "FAIL: expected vulkan route, got: $R_VK" >&2; exit 1; }
    echo "PASS connector_positive_routes drm-xe+opencl+vulkan"

    # Explicit negative CLI contract refusal checks (must exit 1 with exact refusal code)
    expect_refuse() {
        want_pat="$1"
        shift
        rc=0
        out=$($RUN_X86 "$TMP/intel_connector-x86" "$@" 2>&1) || rc=$?
        if [ "$rc" -ne 1 ]; then
            echo "FAIL: expected exit 1 for ($*), got exit=$rc out=$out" >&2
            exit 1
        fi
        printf '%s\n' "$out" | grep -q "$want_pat" || {
            echo "FAIL: expected '$want_pat' for ($*), got: $out" >&2
            exit 1
        }
    }
    expect_refuse "REFUSE code=2 reason=slm_overflow" route xe3-ptl auto rmsnorm 262144 96 16 64
    expect_refuse "REFUSE code=3 reason=grf_budget_exceeded" route xe2-lnl opencl gemm16 0 300 16 64
    expect_refuse "REFUSE code=3 reason=grf_budget_exceeded" route xe3-ptl drm-xe vadd 0 160 16 64
    expect_refuse "REFUSE code=4 reason=invalid_subgroup_simd_width" route xe2-bmg auto vadd 0 64 8 64
    expect_refuse "REFUSE code=5 reason=invalid_workgroup_size" route xe3-ptl auto vadd 0 64 16 2048
    expect_refuse "REFUSE code=6 reason=missing_hardware_feature" route xe2-lnl auto rmsnorm 0 64 16 64 256
    echo "PASS connector_negative_refusals count=6"

    # Honest hardware probe check (missing render node MUST report BLOCKED_HARDWARE / NOT_RUN with exit 3)
    prc=0
    pout=$($RUN_X86 "$TMP/intel_connector-x86" probe /dev/dri/renderD255 2>&1) || prc=$?
    if [ "$prc" -ne 3 ]; then
        echo "FAIL: probe on absent device expected exit 3, got $prc ($pout)" >&2
        exit 1
    fi
    printf '%s\n' "$pout" | grep -q "status=NOT_RUN verdict=BLOCKED_HARDWARE" || {
        echo "FAIL: probe did not report honest BLOCKED_HARDWARE/NOT_RUN: $pout" >&2
        exit 1
    }
    echo "PASS connector_honest_hw_probe ($pout)"
fi

echo "OMEGA-INTEL GATE PASS"
