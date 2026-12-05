"""
gen_wk1_16_vectors.py -- Generate golden $readmemh vectors for Weeks 1-16 Person A testbenches.

Uses edgeasic_model.py as the single authoritative arithmetic reference so every
RTL testbench (TC-SILU, TC-POOL/SPPF, TC-EW, TC-E2E, TC-CHAIN, TC-C2F, TC-HEAD)
verifies bit-exact agreement with the Python golden model.
"""

from __future__ import annotations

import argparse
import os
import numpy as np

from edgeasic_model import (
    ActMode,
    Config,
    RoundMode,
    build_silu_lut,
    c2f_block,
    cbs_stack,
    conv2d_layer,
    elementwise_add_scalar,
    gemm_layer,
    im2col_nhwc,
    maxpool2d,
    pack_lanes,
    pack_raw_export_nhwc,
    sppf_pool_concat,
    to_hex,
)


def write_byte_hex(path: str, arr: np.ndarray) -> None:
    flat = arr.reshape(-1)
    with open(path, "w") as f:
        for v in flat:
            f.write(f"{int(v) & 0xFF:02X}\n")


def write_raw_bytes_hex(path: str, data: bytes) -> None:
    with open(path, "w") as f:
        for b in data:
            f.write(f"{b:02X}\n")


def write_int32_hex(path: str, arr: np.ndarray) -> None:
    flat = arr.reshape(-1)
    with open(path, "w") as f:
        for v in flat:
            f.write(f"{int(v) & 0xFFFFFFFF:08X}\n")


def write_uint24_hex(path: str, arr: np.ndarray) -> None:
    flat = arr.reshape(-1)
    with open(path, "w") as f:
        for v in flat:
            f.write(f"{int(v) & 0xFFFFFF:06X}\n")


def write_gemm_case(
    outdir: str,
    prefix: str,
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    scale: np.ndarray,
    shift: np.ndarray,
    out_int8: np.ndarray,
) -> None:
    """Write flat matrices for tb_e2e_datapath.sv ($readmemh byte/word tables)."""
    write_byte_hex(os.path.join(outdir, f"{prefix}_A.hex"), A)
    write_byte_hex(os.path.join(outdir, f"{prefix}_W.hex"), W)
    write_int32_hex(os.path.join(outdir, f"{prefix}_bias.hex"), bias)
    write_uint24_hex(os.path.join(outdir, f"{prefix}_scale.hex"), scale)
    write_byte_hex(os.path.join(outdir, f"{prefix}_shift.hex"), shift)
    write_byte_hex(os.path.join(outdir, f"{prefix}_exp.hex"), out_int8)


def generate_all(outdir: str, seed: int = 20261206) -> None:
    os.makedirs(outdir, exist_ok=True)
    cfg = Config()
    rng = np.random.default_rng(seed)

    # ------------------------------------------------------------------
    # 1. LUT-SiLU tables (TC-SILU-001/002/003)
    # ------------------------------------------------------------------
    lut0 = build_silu_lut(in_scale=0.05, out_scale=0.05, cfg=cfg)
    lut1 = build_silu_lut(in_scale=0.08, out_scale=0.04, cfg=cfg)
    write_byte_hex(os.path.join(outdir, "silu_lut0.hex"), np.array(lut0, dtype=np.int8))
    write_byte_hex(os.path.join(outdir, "silu_lut1.hex"), np.array(lut1, dtype=np.int8))

    # ------------------------------------------------------------------
    # 2. MaxPool 2x2, 5x5, and SPPF (TC-POOL-001/002, TC-SPPF-001)
    # ------------------------------------------------------------------
    mp_in = rng.integers(-128, 128, size=(4, 4, 4), dtype=np.int8)
    # Ensure one 2x2 window has all-negative values to catch unsigned compare bugs
    mp_in[0:2, 0:2, 0] = np.array([[-120, -45], [-99, -12]], dtype=np.int8)
    mp2_exp = maxpool2d(mp_in, pool_size=2, stride=2, pad=0)
    mp5_exp = maxpool2d(mp_in, pool_size=5, stride=1, pad=2)
    sppf_exp = sppf_pool_concat(mp_in, pool_size=5, repeats=3)

    write_byte_hex(os.path.join(outdir, "pool_in.hex"), mp_in)
    write_byte_hex(os.path.join(outdir, "pool_2x2_exp.hex"), mp2_exp)
    write_byte_hex(os.path.join(outdir, "pool_5x5_exp.hex"), mp5_exp)
    write_byte_hex(os.path.join(outdir, "sppf_exp.hex"), sppf_exp)

    # ------------------------------------------------------------------
    # 3. Elementwise dual-scale residual add vectors (TC-EW-001..003)
    # ------------------------------------------------------------------
    n_ew = 256
    f_ew0 = open(os.path.join(outdir, "ew_in0.hex"), "w")
    f_ew1 = open(os.path.join(outdir, "ew_in1.hex"), "w")
    f_ews0 = open(os.path.join(outdir, "ew_scale0.hex"), "w")
    f_ews1 = open(os.path.join(outdir, "ew_scale1.hex"), "w")
    f_ewsh = open(os.path.join(outdir, "ew_shift.hex"), "w")
    f_ewm = open(os.path.join(outdir, "ew_mask.hex"), "w")
    f_ewe = open(os.path.join(outdir, "ew_exp.hex"), "w")

    for i in range(n_ew):
        if i == 0:
            a0 = [20, -30, 50, -60, 0, 127, -128, 10]
            a1 = [30, 10, -20, -60, 0, 10, -10, -10]
            s0, s1, sh, mask = 256, 256, 8, 0xFF
        elif i == 1:
            a0 = [100, 127, -100, -128, 64, -64, 127, -128]
            a1 = [100, 127, -100, -128, 64, -64, 0, 0]
            s0, s1, sh, mask = 512, 512, 8, 0xFF
        elif i == 2:
            a0 = [40, -40, 80, -80, 15, -15, 100, -100]
            a1 = [20, 60, -20, 40, 30, -30, 50, -50]
            s0, s1, sh, mask = 192, 384, 8, 0x55
        else:
            a0 = [int(v) for v in rng.integers(-128, 128, size=8)]
            a1 = [int(v) for v in rng.integers(-128, 128, size=8)]
            s0 = int(rng.integers(0, 1 << 16))
            s1 = int(rng.integers(0, 1 << 16))
            sh = int(rng.integers(0, 20))
            mask = int(rng.integers(1, 256))

        exp = [
            elementwise_add_scalar(a0[l], a1[l], s0, s1, sh, cfg) if ((mask >> l) & 1) else 0
            for l in range(8)
        ]
        f_ew0.write(to_hex(pack_lanes(a0, 8), 64) + "\n")
        f_ew1.write(to_hex(pack_lanes(a1, 8), 64) + "\n")
        f_ews0.write(f"{s0:06X}\n")
        f_ews1.write(f"{s1:06X}\n")
        f_ewsh.write(f"{sh:02X}\n")
        f_ewm.write(f"{mask:02X}\n")
        f_ewe.write(to_hex(pack_lanes(exp, 8), 64) + "\n")

    for fh in (f_ew0, f_ew1, f_ews0, f_ews1, f_ewsh, f_ewm, f_ewe):
        fh.close()

    # ------------------------------------------------------------------
    # 4. E2E Case 1: Conv2D 3x3 stride-1 pad-1 (TC-E2E-001)
    #    Input: 4x4x3 -> im2col M=16, K=27 (4 K sub-tiles), N=8
    # ------------------------------------------------------------------
    x_c1 = rng.integers(-64, 64, size=(4, 4, 3), dtype=np.int8)
    w_c1 = rng.integers(-64, 64, size=(3, 3, 3, 8), dtype=np.int8)
    b_c1 = rng.integers(-1000, 1000, size=(8,), dtype=np.int64)
    s_c1 = rng.integers(1024, 8192, size=(8,), dtype=np.int64)
    sh_c1 = np.full(8, 16, dtype=np.int64)
    res_c1 = conv2d_layer(x_c1, w_c1, b_c1, s_c1, sh_c1, stride=1, pad=1, cfg=cfg,
                          act_mode=ActMode.LUT_SILU, silu_lut=lut0)
    A_c1, _, _ = im2col_nhwc(x_c1, kernel=3, stride=1, pad=1)
    write_gemm_case(outdir, "e2e_conv3x3", A_c1, w_c1.reshape(27, 8), b_c1, s_c1, sh_c1,
                    res_c1.out_nhwc.reshape(16, 8))

    # ------------------------------------------------------------------
    # 5. E2E Case 2: Partial-tile 1x1 Conv2D (TC-CONV1X1-002/003, TC-MASK-001, TC-E2E-002)
    #    M=5, K=11, N=6 (all non-multiples of 8!)
    # ------------------------------------------------------------------
    A_p = rng.integers(-64, 64, size=(5, 11), dtype=np.int8)
    W_p = rng.integers(-64, 64, size=(11, 6), dtype=np.int8)
    b_p = rng.integers(-500, 500, size=(6,), dtype=np.int64)
    s_p = rng.integers(1024, 4096, size=(6,), dtype=np.int64)
    sh_p = np.full(6, 14, dtype=np.int64)
    res_p = gemm_layer(A_p, W_p, b_p, s_p, sh_p, cfg=cfg, act_mode=ActMode.RELU)
    write_gemm_case(outdir, "e2e_partial", A_p, W_p, b_p, s_p, sh_p, res_p.out_int8)

    # ------------------------------------------------------------------
    # 6. E2E Case 3: Signed Adversarial Negative & Saturation (TC-E2E-003/004)
    #    M=8, K=16, N=8 with extreme -128/+127 values forcing high & low saturation
    # ------------------------------------------------------------------
    A_adv = np.full((8, 16), -128, dtype=np.int8)
    A_adv[4:, :] = 127
    W_adv = np.full((16, 8), -128, dtype=np.int8)
    W_adv[:, 4:] = 127
    b_adv = np.array([100000, -100000, 0, 50000, -50000, 200000, -200000, 0], dtype=np.int64)
    s_adv = np.full(8, 1 << 14, dtype=np.int64)
    sh_adv = np.full(8, 10, dtype=np.int64)
    res_adv = gemm_layer(A_adv, W_adv, b_adv, s_adv, sh_adv, cfg=cfg, act_mode=ActMode.NONE)
    assert res_adv.overflow.events == 0, "ACC_BUFF=33 must not overflow on adversarial K=16"
    write_gemm_case(outdir, "e2e_adv", A_adv, W_adv, b_adv, s_adv, sh_adv, res_adv.out_int8)

    # ------------------------------------------------------------------
    # 7. 5-Layer CBS Stack (TC-CHAIN-001/002/003, TC-PARAM-001)
    #    4x4x8 -> 5 chained 1x1 Conv+Requant+SiLU layers (alternating LUT0/LUT1)
    # ------------------------------------------------------------------
    x_cbs = rng.integers(-64, 64, size=(4, 4, 8), dtype=np.int8)
    write_byte_hex(os.path.join(outdir, "cbs_in.hex"), x_cbs.reshape(16, 8))
    cbs_specs = []
    for li in range(5):
        w_l = rng.integers(-48, 48, size=(1, 1, 8, 8), dtype=np.int8)
        b_l = rng.integers(-500, 500, size=(8,), dtype=np.int64)
        s_l = rng.integers(1024, 6144, size=(8,), dtype=np.int64)
        sh_l = np.full(8, 16, dtype=np.int64)
        lut_l = lut0 if (li % 2 == 0) else lut1
        cbs_specs.append({
            "w": w_l, "bias": b_l, "scale": s_l, "shift": sh_l,
            "stride": 1, "pad": 0, "act_mode": ActMode.LUT_SILU, "silu_lut": lut_l,
        })
    cbs_outs = cbs_stack(x_cbs, cbs_specs, cfg=cfg)
    for li, (spec, out_t) in enumerate(zip(cbs_specs, cbs_outs)):
        write_byte_hex(os.path.join(outdir, f"cbs_l{li}_W.hex"), spec["w"].reshape(8, 8))
        write_int32_hex(os.path.join(outdir, f"cbs_l{li}_bias.hex"), spec["bias"])
        write_uint24_hex(os.path.join(outdir, f"cbs_l{li}_scale.hex"), spec["scale"])
        write_byte_hex(os.path.join(outdir, f"cbs_l{li}_shift.hex"), spec["shift"])
        write_byte_hex(os.path.join(outdir, f"cbs_l{li}_exp.hex"), out_t.reshape(16, 8))

    # ------------------------------------------------------------------
    # 8. C2f Bottleneck Residual Layer (TC-C2F-001)
    #    Tests Conv2D + LUT-SiLU + dual-scale residual add in one hardware pass
    # ------------------------------------------------------------------
    A_res = rng.integers(-48, 48, size=(8, 8), dtype=np.int8)
    W_res = rng.integers(-48, 48, size=(8, 8), dtype=np.int8)
    R_res = rng.integers(-64, 64, size=(8, 8), dtype=np.int8)
    b_res = rng.integers(-300, 300, size=(8,), dtype=np.int64)
    s_res = np.full(8, 2048, dtype=np.int64)
    sh_res = np.full(8, 15, dtype=np.int64)
    c2f_conv = gemm_layer(A_res, W_res, b_res, s_res, sh_res, cfg=cfg,
                          act_mode=ActMode.LUT_SILU, silu_lut=lut0)
    res_s0, res_s1, res_sh = 192, 320, 8
    c2f_exp = np.zeros((8, 8), dtype=np.int8)
    for m in range(8):
        for n in range(8):
            c2f_exp[m, n] = np.int8(
                elementwise_add_scalar(int(c2f_conv.out_int8[m, n]), int(R_res[m, n]),
                                       res_s0, res_s1, res_sh, cfg)
            )
    write_gemm_case(outdir, "c2f_res", A_res, W_res, b_res, s_res, sh_res, c2f_exp)
    write_byte_hex(os.path.join(outdir, "c2f_res_R.hex"), R_res)

    # ------------------------------------------------------------------
    # 9. Three-Scale Detect Head & 64B Raw Export Layout (TC-HEAD-001/002/003)
    #    P3: 4x4x6, P4: 2x2x6, P5: 1x1x6 (1x1 detect head convs, ACT_NONE)
    # ------------------------------------------------------------------
    for sid, (h, w) in enumerate([(4, 4), (2, 2), (1, 1)]):
        x_d = rng.integers(-64, 64, size=(h, w, 8), dtype=np.int8)
        w_d = rng.integers(-48, 48, size=(1, 1, 8, 6), dtype=np.int8)
        b_d = rng.integers(-500, 500, size=(6,), dtype=np.int64)
        s_d = np.full(6, 2048, dtype=np.int64)
        sh_d = np.full(6, 15, dtype=np.int64)
        res_d = conv2d_layer(x_d, w_d, b_d, s_d, sh_d, stride=1, pad=0, cfg=cfg, act_mode=ActMode.NONE)
        write_gemm_case(outdir, f"head_p{sid+3}", x_d.reshape(h * w, 8), w_d.reshape(8, 6),
                        b_d, s_d, sh_d, res_d.out_nhwc.reshape(h * w, 6))
        packed = pack_raw_export_nhwc(res_d.out_nhwc, row_align=64)
        write_raw_bytes_hex(os.path.join(outdir, f"head_p{sid+3}_raw64.hex"), packed)

    print(f"[WK1-16] Successfully generated all golden vectors in {outdir}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="tb/vectors/wk1_16")
    ap.add_argument("--seed", type=int, default=20261206)
    args = ap.parse_args()
    generate_all(args.out, args.seed)
