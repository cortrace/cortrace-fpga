# MMCM 采样时钟：运行时可调相位
日期：2026-11-03
状态：已上板验证（i.MX RT1176 EVK，STM32H743 未复测）
默认比特流仍用 BUFIO 时钟加 IDELAY。本文的 MMCM 模式是编译时可选的另一个比特流，
给"数据与时钟同沿变化"的目标板使用，例如 i.MX RT1176。
---
## 1. 为什么需要
IDDR 在 TRACECLK 的两个沿各采一个半字节。IDELAY 只能把数据推迟最多约 2.4 ns
（32 档，每档约 78 ps）。RT1176 的数据在时钟沿之后 1.4 到 3 ns 才变化，采样点正好落在
跳变带里，要把它移到数据眼中间，需要移动半个位时间（33 MHz 时 7.6 ns，44 MHz 时 5.7 ns）。
IDELAY 够不到。MMCM 的精细移相每步是 VCO 周期的 1/56（VCO 700 MHz 时约 25 ps），
运行时可调，范围远大于 IDELAY。
## 2. 结构
```
TRACECLK ─IBUF─► MMCM ─CLKOUT0─► BUFG ─┬─► IDDR C（采样）
  (D17, MRCC)    │  ▲                   └─► trace_clk（后级 FIFO 写侧）
                 │  └ PSEN/PSINCDEC/PSDONE
                 └ LOCKED ─► mmcm_phase_ctl（ref_200m 域）◄─ CSR 0x14/0x15/0x16
```
- MMCM 的 D 为 1，倍频系数 `MMCM_MULT`，输出分频等于 `MMCM_MULT`，所以输出频率等于
  TRACECLK。VCO 必须在 600 到 1200 MHz，所以一个比特流只覆盖
  `[600, 1200] / MMCM_MULT` MHz。默认 14 对应 42.9 到 85.7 MHz，正好盖住 RT1176 的 44 到 66 MHz 和 H743 的 56 到 83 MHz。
- `mmcm_phase_ctl` 把主机写的目标相位（有符号 10 位，限幅 ±255 步）一步一步送到 MMCM，
  每步约 15 个 PSCLK（200 MHz）周期。它也负责锁定监督：
  - 上电时复位 MMCM。
  - 失锁后 `cur` 清零（MMCM 重新锁定时回到相位 0），锁定后自动走回目标。
  - 失锁超过约 5 ms 就复位 MMCM（时钟消失或变频）。
  - 主机写 CSR 0x16 可以强制复位。
- IDELAY 仍然在数据脚上，可以和 MMCM 相位叠加。
## 3. 构建
```bash
source <Vivado 2021.1>/settings64.sh
cd cortrace-fpga/build
TRACE_USE_MMCM=1 OUTBIT=trace_ddr_stream_mmcm.bit \
  vivado -mode batch -source ../fpga_flow/build_trace_stream.tcl
```
- `TRACE_MMCM_MULT`（默认 14）和 `TRACE_MMCM_CLKIN_NS`（默认 16.0）要和目标的 TRACECLK
  匹配：VCO = 频率 × MULT 必须在 600 到 1200 MHz。
- MMCM 模式下构建脚本把 `trace_data_in` 到 IDDR 的时序检查关掉（`set_false_path`）：相位在
  运行时移动，STA 没法判断。采样是否正确靠相位扫描判断。
- 时序全部满足（M=14：WNS 0.14 ns，WHS 0.03 ns，v1.1.0 基础上）。
- 用 `fpga_flash.sh --sram` 先试，断电后回到 flash 里的设计。
## 4. 控制与读出
| CSR | 作用 |
|---|---|
| 0x14 | 目标相位低 8 位（先写） |
| 0x15 | 目标相位 bit9:8，写入时生效 |
| 0x16 | 任意写：复位 MMCM |
| 读 0xFF95 | `{5'b0, PSDONE 超时, 忙, 已锁定}` |
| 读 0xFF96/0xFF97 | 已到达的相位（有符号 10 位） |
| 读 0xFF98 | 失锁次数（饱和到 255） |
FEATURES 的 bit6 表示比特流有这个功能。`dbg_regfile` 的 `trace_mmcm_locked` 和失锁计数也接到了
这个 MMCM。
主机命令：
```bash
cortrace fpga ctrl set-phase -70 --pin-mhz 52.8   # 等 MMCM 到位，重新武装抓取
cortrace fpga ctrl relock                          # 改了目标的 TRACECLK 频率后
cortrace fpga health                               # 显示锁定、相位和失锁次数
```
目标改了 TRACECLK 频率以后，MMCM 可能失锁，也可能没有失锁但相位关系变了，所以改频率后
先 `relock`，再重新扫相位。
## 4b. 双模比特流（`TRACE_USE_MMCM=2`）
一个比特流里同时带"TRACECLK 直采"和"MMCM"两种采样时钟，用 CSR 0x17 在运行时选：
```bash
TRACE_USE_MMCM=2 TRACE_MMCM_CLKIN_NS=12.0 OUTBIT=trace_ddr_stream_dual.bit \
  vivado -mode batch -source ../fpga_flow/build_trace_stream.tcl
cortrace fpga ctrl set-mode direct     # 上电默认；用 set-tap 调
cortrace fpga ctrl set-mode mmcm       # 用 set-phase 调
```
- 两种时钟经 `BUFGMUX_CTRL` 无毛刺切换，IDDR 和后级 FIFO 只有一份。
- **直采路径不再是 BUFIO，而是全局缓冲**（BUFIO 不能参与时钟复用）。插入延迟变大，最佳 IDELAY tap
  向大数字移动：H743 在 56 MHz 所有 tap 都干净，75 MHz 要 tap 18 以上（0 到 15 有错误），
  默认的 16 在 75 MHz 不够。双模比特流的上电 tap 应该改成 24，现在还是 16（待改，需要重新综合）。
- 这个比特流的输入时序检查关掉了（`set_false_path`），两种模式都靠扫描判断。
- `health` 的 features 里多一项 `selectable sampling clock`，并显示正在用哪一种。
- 时序：WNS 0.15 ns，WHS 0.05 ns。
双模比特流验证（STM32H743，cachecliff，coverage 档每点 0.05 s；timing 档抓 0.3 s 共 4 次）：
| 模式 | 引脚时钟 | 结果 |
|---|---|---|
| 直采 | 56.25 MHz | tap 0 到 31 全部干净；tap 15 timing 档 2 次干净 |
| 直采 | 75 MHz | tap 18 到 31 干净，0 到 15 有错误；tap 24 timing 档 4 次干净（29 万个 slice） |
| MMCM | 75 MHz | 相位 -150 到 0 干净 |
RT1176 在双模比特流的 MMCM 模式下还没验证：验证时 FPGA 接的是 H743。MMCM 模式的时钟链和
MMCM-only 比特流只差一个 `BUFGMUX_CTRL`，H743 上相位窗口与 MMCM-only 一致。

## 4c. 自动校准
`cortrace fpga ctrl calibrate --elf fw.elf` 自动扫采样旋钮并写入干净窗口的中点：直采扫
IDELAY tap（0 到 31），MMCM 扫相位（环形，一个位时间是 `28 × MMCM_MULT` 步，M=14 是 392 步，
窗口可以绕过范围两端）。每个设置抓一小段、用 `cortrace-decode` 解码；采样错误
（`lost-sync` 减去 `resync(TraceOn)`，加 `addr-nacc`）为 0，且事件数不少于粗扫 90 分位的一半，
才算通过。找到最长的通过段，二分到一档，取中点写入，再抓 0.3 s 验证。目标要已经 arm
并且在跑一段变化的程序。设计和判据的由来见 cortrace 仓库的 `docs/04-user-guide.md`
和 `python/cortrace/fpga/calibrate.py` 的文件头。
RT1176，53 MHz，MMCM：窗口 -196 到 -1，选 -99，验证抓取 274034 个事件无采样错误；
重复三次（`--secs 0.03 --no-apply`，每次约 2 分 10 秒）：窗口 -186 到 12、-187 到 11、-189 到 12，选中的
点 -87、-88、-89，宽度 199 到 202 步（约 4.8 ns）。
直采、33 MHz：只有 tap 27 到 31 通过（贴着范围边），低于下限 6 档，不应用。

## 5. 实测（RT1176 EVK，cachecliff）
判据：`E = max(0, lost-sync - resync(TraceOn)) + addr-nacc` 为 0 才算干净；ETM 溢出造成的
`lost-sync` 总和 `resync(TraceOn)` 一样多，不算采样错误。每点先丢一段再抓，0.05 s。
**不要把一次 0.3 s 抓取里 `addr-nacc=0` 当成"干净"**：同一个点重复抓会有几十的差别，这条
判据在本文早先的一版里用错过（见 §7）。
**排线 A（飞线）**：
| 引脚时钟 | 焊盘（时钟/数据） | 只用 IDELAY | MMCM 相位 |
|---|---|---|---|
| 44 MHz | 0x2 / 0x3 | tap 12 到 18 | -120 到 -50 步干净 |
| 53 MHz | 0x2 / 0x2 | 没有干净点 | 最好的点（-70 步）重复抓 0.3 s，`addr-nacc` 55 到 137，不干净 |
| 66 MHz | 0x2 / 0x2 | 解不出 | 没有干净点 |
**排线 B（EVK 一侧 R1881 到 R1885 换成 33 Ω，排线空脚接地）**，焊盘 0x2 / 0x2，M=14，
RAM 镜像（`make RAM=1`），coverage 档：
| 引脚时钟 | MMCM 相位（步） | 说明 |
|---|---|---|
| 44 MHz | -150 到 -30 干净 | 窗口下沿没扫到；XIP 镜像，timing 档 |
| 53 MHz | -190 到 -30 干净，-10 起失败 | 约 3.9 ns 宽；下沿没扫到 |
| 66 MHz | -110 到 -50 干净，-30 起失败 | 约 1.1 到 1.5 ns 宽 |
| 66 MHz，焊盘全 0x3 | 没有干净点 | 快转换在 66 MHz 反而更差 |
- 排线 B 把 53 MHz 从"没有干净点"变成"窗口约 4 ns"，66 MHz 从"解不出"变成"约 1.3 ns"。
  这是这几次测量里改善最大的一项。
- 66 MHz 在 timing 档、相位 -80 步，重复抓 0.3 s：一次 `addr-nacc=0`，一次 8，另外两次
  解码没有结果（目标那时可能没有产生 ETM 数据）。结论只能写到"窗口里大多干净"。
- 两个排线版本用的目标镜像不同（飞线时是 XIP，33 Ω 时 XIP 镜像因板子掉进 ROM 而改成 RAM
  镜像），ETM 流量不同，这里没有隔离这个变量。
- 步长随 VCO 变化（M=14）：44 MHz 约 29 ps，52.8 MHz 约 24 ps，66 MHz 约 19 ps。
### STM32H743 回归（MMCM 比特流 M=14 对默认比特流）
H743 跑 cachecliff 固件（`make CACHECLIFF=1`，`-DPLL_R_OVR` 和 `-DPLL_N_OVR` 改引脚时钟），
数据与时钟中心对齐。FPGA 是 SRAM 里的 MMCM 比特流，coverage 档，每点 0.05 s：
| 引脚时钟 | MMCM 相位（步）干净 |
|---|---|
| 56.25 MHz | -150 到 +100 |
| 75 MHz | -200 到 0（窗口中心约 -100，相位 0 在边缘） |
| 83.3 MHz | +50 到 +225 |
窗口都比 IDELAY 宽，但中心位置随频率变，要按频率扫相位，不能固定写 0。
**timing 档（Perfetto 用的那档），MMCM 比特流，抓 0.3 s，各 4 次**：
| 引脚时钟 | MMCM 相位 | 结果 |
|---|---|---|
| 56.25 MHz | -25 | 4 次都是 29 万个 slice，`lost-sync=0`，`addr-nacc=0` |
| 75 MHz | -100 | 4 次都是 29 万个 slice，`lost-sync=0`，`addr-nacc=0` |
| 83.3 MHz | +140 | 4 次里 2 次 `addr-nacc` 95 和 128、`lost-sync` 1147 和 2269，另 2 次没有事件；+100、+125 也没有事件 |
56 和 75 MHz 相对默认比特流没有回归。83.3 MHz 在 timing 档不稳，默认比特流（v1.1.0，IDELAY
tap 15）只抓了一次，干净（322532 个 slice，无错误），没有重复，所以不能说 83.3 MHz 在默认比特流上
一定稳。同一个相位在 coverage 档干净、timing 档不干净，原因没有查清。
H743 的实际工作点是 56 MHz，75 MHz 稳定，认为没有回归。83.3 MHz 的 timing 档留作遗留问题。
### S32K358 EVB 快脚 B 组（双模，M=16）
日期：2026-11-27
- 构建：`TRACE_USE_MMCM=2 TRACE_MMCM_MULT=16 TRACE_MMCM_CLKIN_NS=25.0 OUTBIT=trace_ddr_stream_dual_m16.bit`，
  覆盖 600 到 1200 除以 16，即 37.5 到 75 MHz，盖住 40 MHz 和 48 MHz。时序全部满足，版本 v1.2.0，
  features 里有 `MMCM sampling clock`、`selectable sampling clock`、`oversampling capture`。用
  `fpga_flash.sh --sram` 载入，不写 flash。
- **双模的 M 最大 17**：双模构建保持 XDC 里 TRACECLK 的 12 ns 约束（83.3 MHz），DRC 按它算 VCO，
  M=24 在布线阶段报 `PDRC-34`（VCO 2000 MHz，上限 1440）。要覆盖更低的频率，得先改双模的约束。
- 实测（EVB 上 trace 走 B 组 PTC1/PTC0/PTD9/PTD8/PTC17，飞线，探头已摘，IDELAY 抽头 16，4 位）：
  | 引脚时钟 | PRBS | 真实 ETM（NuttX stress160 timing 档） |
  |---|---|---|
  | 40 MHz | 相位窗口约 5 ns 全部 100% | clean，lost-sync 0，overflow 0 |
  | 48 MHz | 窗口宽，100% | 所有相位 LOSSY，lost-sync 约 450 每 0.4 s，原因没查 |
  | 60 MHz | 55 到 77%，没有窗口 | 没测 |
  | 80 MHz | 几乎没有数据 | 没测 |
- 60 MHz 时采样 MMCM 反复失锁（半秒约 150 到 200 次；40、48 MHz 为 0），说明 FPGA 收到的 TRACECLK 在
  60 MHz 不是干净时钟，和相位无关。原因没有用示波器看 FPGA 输入脚，推断是飞线或接收端。
- 同一条链路用 200 MHz 过采样抓取，真实 ETM 在 26.7 和 40 MHz 都报 LOSSY，换 MMCM 后 40 MHz 为 clean，
  所以过采样的结果不能用来评价引脚。
- 读失锁计数的注意：`mmcm_unlock` 饱和在 255，改过几次频率就满了。要判断某个频率下是否失锁，
  先把频率设好，再重新载入比特流（SRAM），读 `fpga health` 的 `mmcm_unlock`，抓一段后再读一次。
- 双模比特流的上电抽头还是 16（§4b 里说要改成 24，没有改）。

## 6. 限制
- 一个比特流只覆盖一个频率范围（M=14：42.9 到 85.7 MHz）。DRP 动态改倍频不能和精细移相同时
  用（XAPP888 的参考设计不支持开了精细移相的输出）。低于 42.9 MHz 时请用默认比特流，
  IDELAY 在那里已经够用。
- 相位范围 ±255 步。硬件在多大范围内保持单调我没有查证；实测在 44 到 66 MHz
  的一个位时间内行为合理。
- 失锁期间 MMCM 输出无效，抓到的字节作废，恢复后由解码器重新同步。
- STA 不检查输入时序（见 §3）。
- 目前相位靠手工扫描。`docs/02` 的自动校准设计（已提交，工作区里该文件被删了，未动）
  可以直接把 `set-phase` 当作旋钮。
## 7. 更正记录
本文第一版写过"53 MHz 用 MMCM 干净"，依据是一次 0.3 s 抓取 `addr-nacc=0`。重复测量不成立
（M=14 和 M=16 一样，`addr-nacc` 59 到 137）。已按 §5 改正。
## 8. 和 orbtrace 的关系
orbtrace 上游的 `trace/glue.py` 用 litex 的 `DDRInput`，以 TRACECLK 本身为时钟，没有 PLL、
MMCM、IDELAY 或相位调节（工作区 `orbcode/orbtrace` 里可以核对）。本项目早期的
`docs/history/proposals/35-上游极简采样链直接移植.md` 也是这样判断的，并提过"加一个 90° 相移
的采样 MMCM，但会有 gap 失锁问题"。本文的 `mmcm_phase_ctl` 就是在处理失锁与恢复。
